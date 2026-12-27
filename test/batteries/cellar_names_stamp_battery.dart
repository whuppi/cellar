/// The rewrite of cellar's own metadata names that keeps an object's etag: the
/// laws every store with a [CellarNamesStamper] keeps. Platform-blind; a
/// store's runner registers it with a function that makes a fresh backend.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:cellar/src/contract/capabilities/cellar_names_stamper.dart';
import 'package:test/test.dart';

import '../harness/bytes_by.dart';
import '../harness/timeouts.dart';

const String _seal = 'cellar.enc.seal';
final DateTime _aged = DateTime.utc(2021, 3, 4, 5, 6, 7);

Uint8List _bytes(int length, int salt) =>
    bytesBy(length, (i) => (i * 7 + salt) % 251);

/// Metadata with [value] in place of the seal entry.
Map<String, String> Function(Map<String, String>) _resealed(String value) =>
    (metadata) => {...metadata, _seal: value};

/// The laws of `stampCellarNames`, over the backends [create] makes, each of
/// which offers age stamps.
void runCellarNamesStampBattery(
  String label,
  FutureOr<StorageBackend> Function() create,
) {
  group("a rewrite of cellar's own names — $label", () {
    late StorageBackend backend;
    late List<StoredBytesReport> reports;
    late ObjectInfo before;
    final body = _bytes(3000, 1);

    CellarNamesStamper stamper() =>
        backend.capabilities.ageStamps! as CellarNamesStamper;

    /// Checks that `k` is what it was, but for [metadata].
    Future<void> expectKept(Map<String, String> metadata) async {
      final after = (await backend.head('k'))!;
      expect(after.metadata, metadata);
      expect(after.etag, before.etag);
      expect(after.lastModified, before.lastModified);
      expect(after.agedFrom, before.agedFrom);
      expect(after.storedBytes, before.storedBytes);
      expect(after.contentType, 'c/t');
      expect(await backend.read('k'), body);
      expect(reports, isEmpty, reason: 'no stored bytes changed');
    }

    setUp(() async {
      backend = await create();
      addTearDown(backend.dispose);
      await backend.write(
        'k',
        body,
        WriteOptions(
          contentType: 'c/t',
          metadata: const {'m': '1', _seal: 'one'},
          agedFrom: _aged,
        ),
      );
      before = (await backend.head('k'))!;
      reports = [];
      backend.capabilities.storedBytes?.listen(reports.add);
    });

    for (final durable in [true, false]) {
      test('a name takes its new value, and the etag, the times, the age stamp '
          'and the bytes stay, durable: $durable', () async {
        Map<String, String>? given;
        await stamper().stampCellarNames('k', (metadata) {
          given = Map.of(metadata);
          return _resealed('two')(metadata);
        }, durable: durable);
        expect(given, {'m': '1', _seal: 'one'});
        await expectKept({'m': '1', _seal: 'two'});
      }, timeout: t(20));
    }

    test('a name of cellar is added, and one is taken away', () async {
      await stamper().stampCellarNames(
        'k',
        (metadata) => {'m': metadata['m']!, 'cellar.enc.hint.x': 'h'},
      );
      await expectKept({'m': '1', 'cellar.enc.hint.x': 'h'});
    }, timeout: t(20));

    final foreign = <String, Map<String, String> Function(Map<String, String>)>{
      'changes': (metadata) => {...metadata, _seal: 'two', 'm': '2'},
      'adds': (metadata) => {...metadata, _seal: 'two', 'n': '1'},
      'removes': (metadata) => {_seal: 'two'},
    };
    for (final MapEntry(key: what, value: rewrite) in foreign.entries) {
      test("a rewrite that $what a name that is not cellar's is a StateError, "
          'and nothing changes', () async {
        await expectLater(
          stamper().stampCellarNames('k', rewrite),
          throwsStateError,
        );
        await expectKept({'m': '1', _seal: 'one'});
      }, timeout: t(20));
    }

    test('a rewrite that throws changes nothing', () async {
      final thrown = _RewriteFailed();
      await expectLater(
        stamper().stampCellarNames('k', (_) => throw thrown),
        throwsA(same(thrown)),
      );
      await expectKept({'m': '1', _seal: 'one'});
    }, timeout: t(20));

    test('with the etag of the object it lands, and with another it is a '
        'PreconditionFailedError that changes nothing', () async {
      await expectLater(
        stamper().stampCellarNames(
          'k',
          _resealed('two'),
          ifMatch: 'another-etag',
        ),
        throwsA(
          isA<PreconditionFailedError>().having((e) => e.key, 'key', 'k'),
        ),
      );
      await expectKept({'m': '1', _seal: 'one'});

      await stamper().stampCellarNames(
        'k',
        _resealed('two'),
        ifMatch: before.etag,
      );
      await expectKept({'m': '1', _seal: 'two'});
      await stamper().stampCellarNames(
        'k',
        _resealed('three'),
        ifMatch: before.etag,
      );
      await expectKept({'m': '1', _seal: 'three'});
    }, timeout: t(20));

    test('an etag for a key that holds nothing is a '
        'PreconditionFailedError', () async {
      await expectLater(
        stamper().stampCellarNames(
          'none',
          _resealed('two'),
          ifMatch: before.etag,
        ),
        throwsA(
          isA<PreconditionFailedError>().having((e) => e.key, 'key', 'none'),
        ),
      );
      expect(await backend.exists('none'), isFalse);
    }, timeout: t(20));

    test('a key that holds nothing is an ObjectNotFoundError without an '
        'etag', () async {
      await expectLater(
        stamper().stampCellarNames('none', _resealed('two')),
        throwsA(isA<ObjectNotFoundError>().having((e) => e.key, 'key', 'none')),
      );
      expect(await backend.exists('none'), isFalse);
    }, timeout: t(20));

    test("a caller's metadata change afterwards carries the rewritten name and "
        'takes a new etag', () async {
      await stamper().stampCellarNames('k', _resealed('two'));
      await StorageScope(backend)
          .replaceMetadata('k', contentType: 'c/t', metadata: {'m': '2'});
      final after = (await backend.head('k'))!;
      expect(after.metadata, {'m': '2', _seal: 'two'});
      expect(after.etag, isNot(before.etag));
    }, timeout: t(20));

    test('Cellar.changes says nothing of it', () async {
      final cellar = Cellar.withBackends({
        'main': backend,
      }, defaultBucket: 'main');
      addTearDown(cellar.dispose);
      await cellar.open();
      final changed = <String>[];
      final sentinel = Completer<void>();
      final listening = cellar.changes.listen((change) {
        if (change is! KeyChanged) return;
        changed.add(change.key);
        if (change.key == 'after') sentinel.complete();
      });
      addTearDown(listening.cancel);

      await stamper().stampCellarNames('k', _resealed('two'));
      await cellar.write('after', Uint8List(1));
      await sentinel.future;

      expect(changed, ['after']);
      expect((await backend.head('k'))!.metadata, {'m': '1', _seal: 'two'});
    }, timeout: t(20));
  });
}

final class _RewriteFailed implements Exception {}
