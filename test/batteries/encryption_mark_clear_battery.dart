/// The encryption mark through a clear, by the ruling of part 19: a store is born
/// 2 only on proof that it holds nothing but cellar's own state; a mark the layer
/// owes is written before its next change; a write-back that cannot land is
/// reported. The inner store here is a test double that counts and fails writes
/// of the mark, on the two shapes a clear can take: an inner store with a clearer
/// and one without.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/src/decorators/encrypted/format/encrypted_format.dart';
import 'package:cellar/src/rules/key_validation.dart'
    show encryptedStateKey, stateKey;
import 'package:cellar/testing.dart' show MemoryPartStore;
import 'package:test/test.dart';

import '../harness/in_memory_backend.dart';
import '../harness/test_encryption.dart';

/// An inner store that counts the writes of the encryption mark, fails them when
/// told to, and runs [beforeMarkWrite] once before the next one. It offers the
/// capabilities of its inner store, so a layer above takes its clearer.
final class _MarkWrites extends ForwardingBackend {
  _MarkWrites(super.inner);

  /// How many of the next mark writes fail.
  int marksToFail = 0;

  /// Whether every mark write fails.
  bool failAll = false;

  /// How many writes of the mark reached this store.
  int markWrites = 0;

  /// Run once before the next mark write, and then cleared.
  Future<void> Function()? beforeMarkWrite;

  @override
  BackendCapabilities get capabilities => inner.capabilities;

  @override
  Future<void> write(
    String key,
    Uint8List bytes, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    if (key == encryptedStateKey) {
      markWrites++;
      final before = beforeMarkWrite;
      beforeMarkWrite = null;
      if (before != null) await before();
      if (failAll || marksToFail > 0) {
        if (marksToFail > 0) marksToFail--;
        throw WriteError(key, cause: 'injected: the mark write fails');
      }
    }
    return inner.write(key, bytes, options);
  }
}

/// One store of the two shapes: `clearer` has an inner clearer, `delete` has none
/// and clears by a prefix delete.
({_MarkWrites mark, StorageBackend raw}) _store(String shape) {
  final StorageBackend raw = shape == 'clearer'
      ? PartStoreBackend(store: MemoryPartStore())
      : InMemoryBackend();
  return (mark: _MarkWrites(raw), raw: raw);
}

/// The layer over [inner], which also reads the objects of 1.0.0: a store born
/// at 1 may hold them.
EncryptedBackend _layer(StorageBackend inner) => encryptedOver(
  inner,
  encryption: testEncryption(encryptorFormat: testEncryptorFormat()),
);

/// A clear of the whole store, as `Cellar.clearBucket` makes it on [shape].
Future<void> _clearAll(EncryptedBackend layer, String shape) =>
    shape == 'clearer'
    ? layer.capabilities.clearer!.clear()
    : layer.deletePrefix('');

final _plain = Uint8List.fromList([7, 8, 9, 10]);

Future<void> _mark(StorageBackend raw, Map<String, Object?> facts) => raw.write(
  encryptedStateKey,
  Uint8List.fromList(utf8.encode(jsonEncode(facts))),
  const WriteOptions(encrypt: false),
);

void runEncryptionMarkClearBattery() {
  group('the encryption mark through a clear (part 19)', () {
    for (final shape in ['clearer', 'delete']) {
      test(
        '$shape: a clear whose mark write-back fails throws a WriteError',
        () async {
          final s = _store(shape);
          final layer = _layer(s.mark);
          await layer.write('a', _plain);
          s.mark.marksToFail = 1;
          await expectLater(
            _clearAll(layer, shape),
            throwsA(isA<WriteError>()),
          );
        },
      );

      test(
        '$shape: the next write writes the mark first, and a reopen reads the '
        'facts the store had',
        () async {
          final s = _store(shape);
          await _mark(s.raw, {'v': 2, 'born': 2, 'minor': 1, 'future': 'keep'});
          final layer = _layer(s.mark);
          await layer.write('a', _plain);
          s.mark.marksToFail = 1;
          await expectLater(
            _clearAll(layer, shape),
            throwsA(isA<WriteError>()),
          );

          await layer.write('p', _plain);
          expect(jsonDecode(utf8.decode(await s.raw.read(encryptedStateKey))), {
            'v': 2,
            'born': 2,
            'minor': 1,
            'future': 'keep',
          });
          final again = _layer(s.mark);
          expect(await again.read('p'), _plain);
        },
      );

      test('$shape: a covering delete whose mark write-back fails throws a '
          'WriteError', () async {
        final s = _store(shape);
        final layer = _layer(s.mark);
        await layer.write('a', _plain);
        s.mark.marksToFail = 1;
        await expectLater(layer.deletePrefix(''), throwsA(isA<WriteError>()));
      });

      test(
        '$shape: an open whose mark write fails, then a write: the mark lands '
        'before the object, born 2',
        () async {
          final s = _store(shape);
          s.mark.marksToFail = 1;
          final layer = _layer(s.mark);
          await layer.write('a', _plain);
          expect((await readEncryptedFormatMark(s.raw)).born, 2);
          expect(await layer.read('a'), _plain);
        },
      );

      test(
        '$shape: an open whose mark cannot be written: the write throws, and '
        'nothing is stored',
        () async {
          final s = _store(shape);
          s.mark.failAll = true;
          final layer = _layer(s.mark);
          await expectLater(
            layer.write('a', _plain),
            throwsA(isA<WriteError>()),
          );
          expect(await s.raw.exists('a'), isFalse);
        },
      );

      test('$shape: a store of one object and no mark opens born 1', () async {
        final s = _store(shape);
        await s.raw.write('q', _plain);
        final layer = _layer(s.mark);
        await layer.head('q');
        expect((await readEncryptedFormatMark(s.raw)).born, 1);
      });

      test(
        '$shape: a store of only the bucket state and no mark opens born 2',
        () async {
          final s = _store(shape);
          await s.raw.write(stateKey, _plain);
          final layer = _layer(s.mark);
          await layer.head('q');
          expect((await readEncryptedFormatMark(s.raw)).born, 2);
        },
      );

      test(
        '$shape: another writer writes inside the window, the write-back lands: '
        'the mark has the facts and the other object reads',
        () async {
          final s = _store(shape);
          await _mark(s.raw, {'v': 2, 'born': 2, 'minor': 1, 'future': 'keep'});
          final a = _layer(s.mark);
          await a.write('a', _plain);
          final b = _layer(s.mark);
          await b.head('a');
          s.mark.beforeMarkWrite = () => b.write('b', _plain);
          await _clearAll(a, shape);
          expect(jsonDecode(utf8.decode(await s.raw.read(encryptedStateKey))), {
            'v': 2,
            'born': 2,
            'minor': 1,
            'future': 'keep',
          });
          expect(await _layer(s.mark).read('b'), _plain);
        },
      );

      test(
        '$shape: a write-back lost, both instances closed, the other instance '
        'wrote in the window: the reopen is born 1, and every object reads',
        () async {
          final s = _store(shape);
          final a = _layer(s.mark);
          await a.write('z', _plain);
          final b = _layer(s.mark);
          await b.write('y', _plain);
          s.mark.marksToFail = 1;
          await expectLater(_clearAll(a, shape), throwsA(isA<WriteError>()));
          await b.write('b', _plain);
          final again = _layer(s.mark);
          expect(await again.read('b'), _plain);
          expect((await readEncryptedFormatMark(s.raw)).born, 1);
        },
      );

      test(
        '$shape: a plain object with the bare encrypted name, put in raw after a '
        'lost write-back, reads under the born-1 rule it now falls under',
        () async {
          final s = _store(shape);
          final a = _layer(s.mark);
          await a.write('a', _plain);
          s.mark.marksToFail = 1;
          await expectLater(_clearAll(a, shape), throwsA(isA<WriteError>()));
          await s.raw.write(
            'r',
            _plain,
            const WriteOptions(metadata: {'encrypted': 'true'}),
          );
          // The bare name is a claim there, and the bytes hold no header.
          final again = _layer(s.mark);
          expect(await again.read('r'), _plain);
          expect((await again.head('r'))!.encrypted, isFalse);
        },
      );

      test(
        '$shape: each prefix that covers the mark keeps it; one that does not '
        'makes no call to the mark',
        () async {
          for (final prefix in ['', '.', '.cellar-state-e', 'a']) {
            final s = _store(shape);
            await _mark(s.raw, {
              'v': 2,
              'born': 2,
              'minor': 1,
              'future': 'keep',
            });
            final layer = _layer(s.mark);
            await layer.write('a', _plain);
            final before = s.mark.markWrites;
            await layer.deletePrefix(prefix);
            expect(
              jsonDecode(utf8.decode(await s.raw.read(encryptedStateKey))),
              {'v': 2, 'born': 2, 'minor': 1, 'future': 'keep'},
              reason: 'prefix "$prefix"',
            );
            final covers = encryptedStateKey.startsWith(prefix);
            expect(
              s.mark.markWrites - before,
              covers ? 1 : 0,
              reason: 'prefix "$prefix"',
            );
          }
        },
      );
    }
  });

  group('the owing instance merges into the mark it finds (part 21)', () {
    for (final shape in ['clearer', 'delete']) {
      // A clear loses its write-back, and another writer opens in the window and
      // writes its own mark before the owing instance's next change.
      Future<({_MarkWrites mark, StorageBackend raw, EncryptedBackend owing})>
      windowOpened(
        Map<String, Object> facts, {
        Map<String, Object> raised = const {},
      }) async {
        final s = _store(shape);
        await _mark(s.raw, facts);
        final a = _layer(s.mark);
        await a.write('a', _plain);
        // A later build raises the gates while this instance runs (P1's limit):
        // the instance wrote under the mark before, and clears under the raised one.
        await _mark(s.raw, {...facts, ...raised});
        s.mark.marksToFail = 1;
        await expectLater(_clearAll(a, shape), throwsA(isA<WriteError>()));
        await _layer(s.mark).head('a');
        return (mark: s.mark, raw: s.raw, owing: a);
      }

      test('$shape: the owing instance merges its facts into the mark another '
          'writer wrote in the window', () async {
        final s = await windowOpened(
          {'v': 2, 'born': 1, 'minor': 1, 'future': 'keep'},
          raised: {'writer': 1},
        );
        await s.owing.write('x', _plain);
        expect(jsonDecode(utf8.decode(await s.raw.read(encryptedStateKey))), {
          'v': 2,
          'born': 1,
          'minor': 1,
          'writer': 1,
          'future': 'keep',
        });
      });

      test(
        '$shape: a field the other writer’s mark holds is kept with the owing '
        'instance’s',
        () async {
          final s = await windowOpened(
            {'v': 2, 'born': 1, 'minor': 1, 'future': 'keep'},
            raised: {'writer': 1},
          );
          final found = jsonDecode(
            utf8.decode(await s.raw.read(encryptedStateKey)),
          ) as Map<String, dynamic>;
          await _mark(s.raw, {...found, 'other': 'x'});
          await s.owing.write('x', _plain);
          expect(jsonDecode(utf8.decode(await s.raw.read(encryptedStateKey))), {
            'v': 2,
            'born': 1,
            'minor': 1,
            'writer': 1,
            'future': 'keep',
            'other': 'x',
          });
        },
      );

      test(
        '$shape: an instance opened after the merge refuses to write, as the '
        'later writer’s mark asks',
        () async {
          final s = await windowOpened(
            {'v': 2, 'born': 1, 'minor': 1, 'future': 'keep'},
            raised: {'writer': 1},
          );
          await s.owing.write('x', _plain);
          await expectLater(
            _layer(s.mark).write('z', _plain),
            throwsA(
              isA<IncompatibleStoreError>().having(
                (e) => e.readable,
                'readable',
                isTrue,
              ),
            ),
          );
        },
      );
    }
  });
}
