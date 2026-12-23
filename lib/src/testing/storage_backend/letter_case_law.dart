import 'package:cellar/backend.dart';

import 'package:cellar/src/testing/kit/expect.dart';
import 'package:cellar/src/testing/kit/suite.dart';
import 'package:cellar/src/testing/storage_backend/fixture_bytes.dart';
import 'package:cellar/src/testing/storage_backend/spelling_objects.dart';

/// Keys that differ only in letter case are different objects.
void letterCaseLaw(Suite s, StorageBackend Function() backend) {
  final expect = s.expect;
  final objects = SpellingObjects(backend);

  /// The checks of a group of keys that differ only in letter case. [prefixes]
  /// maps each raw prefix to the keys it must list. [deleted] is deleted, and
  /// [copy] and [move] are a source and a destination that is a letter-case
  /// twin of an existing key. [removedBy] is a raw prefix that removes
  /// [removed], and leaves every other key whole.
  void caseGroup({
    required List<String> keys,
    required Map<String, List<String>> prefixes,
    required String deleted,
    required (String, String) copy,
    required (String, String) move,
    required String removedBy,
    required List<String> removed,
  }) {
    final label = keys.join(', ');
    s.group('keys that differ only in letter case: $label', () {
      s.check('each of $label keeps its own bytes, content type, metadata and '
          'size', () async {
        await objects.writeEach(keys);
        for (var i = 0; i < keys.length; i++) {
          await objects.expectOwn(keys, i);
        }
      });

      s.check('a prefix lists only the keys of its own letter case, $label', () async {
        await objects.writeEach(keys);
        for (final entry in prefixes.entries) {
          expect(
            await objects.keysUnder(entry.key),
            entry.value.toSet(),
            reason:
                'this store lists other keys under `${entry.key}`: a prefix '
                'is matched byte for byte, so give each key a name of its own, '
                'or compare keys byte for byte',
          );
        }
      });

      s.check('deleting $deleted leaves its twins whole, $label', () async {
        await objects.writeEach(keys);
        await backend().delete(deleted);
        expect(
          await backend().exists(deleted),
          isFalse,
          reason: 'this store keeps `$deleted` after its delete',
        );
        for (var i = 0; i < keys.length; i++) {
          if (keys[i] == deleted) continue;
          await objects.expectOwn(
            keys,
            i,
            why:
                'this store lost `${keys[i]}` when `$deleted` was deleted: give '
                'each key a name of its own, or compare keys byte for byte',
          );
        }
      });

      s.check('a copy beside ${copy.$2} leaves $label whole', () async {
        await objects.writeEach(keys);
        await backend().copy(copy.$1, copy.$2);
        final source = keys.indexOf(copy.$1);
        final copied = await backend().read(copy.$2);
        expect(
          copied,
          equals(bytes('body $source')),
          reason: objects.answerOf(keys, copy.$2, copied),
        );
        for (var i = 0; i < keys.length; i++) {
          await objects.expectOwn(keys, i);
        }
      });

      s.check('a move beside ${move.$2} leaves the destination whole and no '
          'source, $label', () async {
        final mover = backend().capabilities.mover;
        if (mover == null) {
          s.notApplicable('this backend offers no mover');
        }
        await objects.writeEach(keys);
        await mover.move(move.$1, move.$2);
        expect(
          await backend().exists(move.$1),
          isFalse,
          reason: 'this store keeps `${move.$1}` after its move',
        );
        final source = keys.indexOf(move.$1);
        final moved = await backend().read(move.$2);
        expect(
          moved,
          equals(bytes('body $source')),
          reason: objects.answerOf(keys, move.$2, moved),
        );
        for (var i = 0; i < keys.length; i++) {
          if (keys[i] == move.$1) continue;
          await objects.expectOwn(keys, i);
        }
      });

      s.check('deletePrefix of $removedBy removes ${removed.join(', ')} and '
          'nothing else, $label', () async {
        await objects.writeEach(keys);
        await backend().deletePrefix(removedBy);
        for (var i = 0; i < keys.length; i++) {
          if (removed.contains(keys[i])) {
            expect(
              await backend().exists(keys[i]),
              isFalse,
              reason:
                  'this store keeps `${keys[i]}` after deletePrefix of '
                  '`$removedBy`',
            );
          } else {
            await objects.expectOwn(
              keys,
              i,
              why:
                  'this store lost `${keys[i]}` to deletePrefix of `$removedBy`, '
                  'a prefix that differs from it in letter case: prefixes are '
                  'matched byte for byte',
            );
          }
        }
      });
    });
  }

  caseGroup(
    keys: const ['aA', 'aa', 'AA'],
    prefixes: const {
      'a': ['aA', 'aa'],
      'AA': ['AA'],
    },
    deleted: 'aa',
    copy: ('aA', 'Aa'),
    move: ('AA', 'Aa'),
    removedBy: 'aa',
    removed: const ['aa'],
  );

  caseGroup(
    keys: const ['Photos/x', 'photos/y', 'photos/X'],
    prefixes: const {
      'photos/': ['photos/y', 'photos/X'],
      'Photos/': ['Photos/x'],
    },
    deleted: 'photos/y',
    copy: ('photos/X', 'Photos/y'),
    move: ('Photos/x', 'Photos/Y'),
    removedBy: 'photos/',
    removed: const ['photos/y', 'photos/X'],
  );
}
