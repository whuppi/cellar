import 'package:cellar/backend.dart';

import 'package:cellar/src/contract/capabilities/object_mover.dart'
    show AgeKeepingMover;
import 'package:cellar/src/testing/kit/expect.dart';
import 'package:cellar/src/testing/kit/list_all.dart';
import 'package:cellar/src/testing/kit/real_time.dart';
import 'package:cellar/src/testing/kit/suite.dart';
import 'package:cellar/src/testing/storage_backend/fixture_bytes.dart';

/// Moving an object through a scope, and the mover capability.
void moveLaw(Suite s, StorageBackend Function() backend) {
  final expect = s.expect;
  // ── move through a scope — copy, then delete the source ─────────────
  s.group('move through a scope', () {
    late StorageScope scope;
    s.setUp(() => scope = StorageScope(backend()));

    s.check('to another key leaves the destination and no source', () async {
      await scope.write(
        'from',
        bytes('payload'),
        const WriteOptions(contentType: 'c/t', metadata: {'m': '1'}),
      );
      await scope.move('from', 'to');
      expect(await scope.exists('from'), isFalse);
      expect(await scope.read('to'), equals(bytes('payload')));
      final info = (await scope.head('to'))!;
      expect(info.contentType, 'c/t');
      expect(info.metadata['m'], '1');
    });

    s.check('onto its own key leaves the object whole', () async {
      final data = sized(150 * 1024);
      await scope.write(
        'same',
        data,
        const WriteOptions(contentType: 'c/t', metadata: {'m': '1'}),
      );
      await scope.move('same', 'same');
      expect(await scope.exists('same'), isTrue);
      expect(await scope.read('same'), equals(data));
      final info = (await scope.head('same'))!;
      expect(info.contentType, 'c/t');
      expect(info.metadata['m'], '1');
    });

    s.check('a missing source throws ObjectNotFoundError', () {
      expect(
        scope.move('nope', 'to'),
        throwsA(isA<ObjectNotFoundError>().having((e) => e.key, 'key', 'nope')),
      );
    });

    s.check('a missing key onto itself throws ObjectNotFoundError', () {
      expect(
        scope.move('nope', 'nope'),
        throwsA(isA<ObjectNotFoundError>().having((e) => e.key, 'key', 'nope')),
      );
    });
  });

  // ── the mover capability — the promise of ObjectMover ────────────────
  s.group('the mover capability', () {
    /// The mover of this backend, or null when it offers none: a backend
    /// that offers none is moved by `StorageScope` with a copy and a delete,
    /// which the group above holds.
    ObjectMover? mover() => backend().capabilities.mover;

    Future<void> run(Future<void> Function(ObjectMover mover) body) async {
      final offered = mover();
      if (offered == null) {
        s.notApplicable('this backend offers no mover');
      }
      await body(offered);
    }

    s.check('moves the bytes, the content type and the metadata', () async {
      await run((mover) async {
        final data = sized(150 * 1024);
        await backend().write(
          'from',
          data,
          const WriteOptions(contentType: 'c/t', metadata: {'m': '1'}),
        );
        await mover.move('from', 'to');
        expect(await backend().read('to'), equals(data));
        final info = (await backend().head('to'))!;
        expect(info.contentType, 'c/t');
        expect(info.metadata, {'m': '1'});
        expect(info.size, data.length);
      });
    });

    // An unencrypted object keeps its time over every mover. An encrypted one
    // keeps it where the encryption layer says that the store below can;
    // elsewhere it is written again, and may take the time of the move.
    s.check('keeps the time the object was written', () async {
      await run((mover) async {
        final keepsSealed =
            mover is! AgeKeepingMover || mover.keepsTimeOfSealed;
        for (final (from, to, options) in [
          ('from', 'to', const WriteOptions()),
          if (backend().capabilities.encryption)
            ('sealed', 'moved', const WriteOptions(encrypt: true)),
        ]) {
          await backend().write(from, bytes('x'), options);
          final before = (await backend().head(from))!;
          // Long enough that a copy would be stamped later.
          await clockMovesOn(
            const Duration(milliseconds: 25),
            so: 'a copy stamped later would carry a later time',
          );
          await mover.move(from, to);
          final after = (await backend().head(to))!.lastModified;
          if (before.encrypted && !keepsSealed) {
            expect(after.isBefore(before.lastModified), isFalse);
          } else {
            expect(after, before.lastModified);
          }
        }
      });
    });

    s.check('onto its own key leaves the object as it is', () async {
      await run((mover) async {
        final data = sized(150 * 1024);
        await backend().write(
          'same',
          data,
          WriteOptions(
            contentType: 'c/t',
            metadata: const {'m': '1'},
            agedFrom: backend().capabilities.ageStamps == null
                ? null
                : DateTime.utc(2025),
          ),
        );
        final before = (await backend().head('same'))!;
        await mover.move('same', 'same');
        expect(await backend().exists('same'), isTrue);
        expect(await backend().read('same'), equals(data));
        final after = (await backend().head('same'))!;
        expect(after.contentType, 'c/t');
        expect(after.metadata, {'m': '1'});
        expect(after.size, data.length);
        expect(after.etag, before.etag);
        expect(after.agedFrom, before.agedFrom);
        expect(after.lastModified, before.lastModified);
      });
    });

    s.check('a missing key onto itself throws ObjectNotFoundError naming it, '
        'and stores nothing', () async {
      await run((mover) async {
        await expectLater(
          mover.move('nope', 'nope'),
          throwsA(
            isA<ObjectNotFoundError>().having((e) => e.key, 'key', 'nope'),
          ),
        );
        expect(await backend().exists('nope'), isFalse);
      });
    });

    s.check('leaves no object at the source', () async {
      await run((mover) async {
        await backend().write('from', bytes('x'));
        await backend().write('other', bytes('y'));
        await mover.move('from', 'to');
        expect(await backend().exists('from'), isFalse);
        expect(await backend().head('from'), isNull);
        expect(
          (await listAll(backend(), '')).map((o) => o.key),
          unorderedEquals(['to', 'other']),
        );
        await expectLater(
          backend().read('from'),
          throwsA(isA<ObjectNotFoundError>()),
        );
      });
    });

    s.check('replaces a destination, and its content type and metadata '
        'with it', () async {
      await run((mover) async {
        await backend().write(
          'from',
          bytes('new'),
          const WriteOptions(contentType: 'new/t', metadata: {'a': '1'}),
        );
        await backend().write(
          'to',
          bytes('old bytes'),
          const WriteOptions(contentType: 'old/t', metadata: {'b': '2'}),
        );
        await mover.move('from', 'to');
        expect(await backend().read('to'), equals(bytes('new')));
        final info = (await backend().head('to'))!;
        expect(info.contentType, 'new/t');
        expect(info.metadata, {'a': '1'});
      });
    });

    s.check('gives a destination with metadata the none of a source with '
        'none', () async {
      await run((mover) async {
        await backend().write('from', bytes('new'));
        await backend().write(
          'to',
          bytes('old'),
          const WriteOptions(contentType: 'old/t', metadata: {'b': '2'}),
        );
        await mover.move('from', 'to');
        expect(await backend().read('to'), equals(bytes('new')));
        final info = (await backend().head('to'))!;
        expect(info.contentType, isNull);
        expect(info.metadata, isEmpty);
      });
    });

    s.check('a missing source throws ObjectNotFoundError naming it, and the '
        'destination stays as it was', () async {
      await run((mover) async {
        await backend().write(
          'to',
          bytes('before'),
          const WriteOptions(contentType: 'c/t', metadata: {'m': '1'}),
        );
        await expectLater(
          mover.move('nope', 'to'),
          throwsA(
            isA<ObjectNotFoundError>().having((e) => e.key, 'key', 'nope'),
          ),
        );
        expect(await backend().read('to'), equals(bytes('before')));
        final info = (await backend().head('to'))!;
        expect(info.contentType, 'c/t');
        expect(info.metadata, {'m': '1'});
        expect(await backend().exists('nope'), isFalse);
      });
    });

    s.check('a destination below an object is a KeyConflictError, and the '
        'source stays whole', () async {
      await run((mover) async {
        await backend().write(
          'from',
          bytes('payload'),
          const WriteOptions(contentType: 'c/t', metadata: {'m': '1'}),
        );
        await backend().write('a', bytes('x'));
        await expectLater(
          mover.move('from', 'a/y'),
          throwsA(isA<KeyConflictError>()),
        );
        expect(await backend().read('from'), equals(bytes('payload')));
        final info = (await backend().head('from'))!;
        expect(info.contentType, 'c/t');
        expect(info.metadata, {'m': '1'});
        expect(await backend().exists('a/y'), isFalse);
        expect(await backend().read('a'), equals(bytes('x')));
      });
    });

    s.check('a destination that is the folder of an object is a '
        'KeyConflictError, and the source stays whole', () async {
      await run((mover) async {
        await backend().write(
          'from',
          bytes('payload'),
          const WriteOptions(contentType: 'c/t', metadata: {'m': '1'}),
        );
        await backend().write('a/x', bytes('x'));
        await expectLater(
          mover.move('from', 'a'),
          throwsA(isA<KeyConflictError>()),
        );
        expect(await backend().read('from'), equals(bytes('payload')));
        final info = (await backend().head('from'))!;
        expect(info.contentType, 'c/t');
        expect(info.metadata, {'m': '1'});
        expect(await backend().read('a/x'), equals(bytes('x')));
        expect(await backend().exists('a'), isFalse);
      });
    });

    s.check('a destination below the source is a KeyConflictError, and the '
        'source stays whole', () async {
      await run((mover) async {
        await backend().write(
          'a',
          bytes('payload'),
          const WriteOptions(contentType: 'c/t', metadata: {'m': '1'}),
        );
        await expectLater(
          mover.move('a', 'a/x'),
          throwsA(isA<KeyConflictError>()),
        );
        expect(await backend().read('a'), equals(bytes('payload')));
        final info = (await backend().head('a'))!;
        expect(info.contentType, 'c/t');
        expect(info.metadata, {'m': '1'});
        expect(await backend().exists('a/x'), isFalse);
        expect((await listAll(backend(), '')).map((o) => o.key), ['a']);
      });
    });

    s.check('a destination that is the folder of the source is a '
        'KeyConflictError, and the source stays whole', () async {
      await run((mover) async {
        await backend().write(
          'a/x',
          bytes('payload'),
          const WriteOptions(contentType: 'c/t', metadata: {'m': '1'}),
        );
        await expectLater(
          mover.move('a/x', 'a'),
          throwsA(isA<KeyConflictError>()),
        );
        expect(await backend().read('a/x'), equals(bytes('payload')));
        final info = (await backend().head('a/x'))!;
        expect(info.contentType, 'c/t');
        expect(info.metadata, {'m': '1'});
        expect(await backend().exists('a'), isFalse);
        expect((await listAll(backend(), '')).map((o) => o.key), ['a/x']);
      });
    });
  });
}
