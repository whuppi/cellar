/// An old object whose chunks cannot be the ones its layer wrote is refused by
/// every read, and stays where it is: a copy of what is left would hide the
/// damage. The layer filled every chunk but the last, and wrote no empty one.
/// A size that disagrees with whole chunks is no damage: a caller's metadata
/// could replace it, and the older build read by the chunks.
library;

import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/src/decorators/chunked_upgrade/chunked_backend_upgrade.dart'
    show chunkedBackendUpgradeDrained;
import 'package:test/test.dart';

import '../harness/in_memory_backend.dart';
import '../harness/part_stacks.dart';
import '../harness/timeouts.dart';
import 'chunk_unchecked_copy_battery.dart' show writeOldK;

final Uint8List _whole = Uint8List.fromList([for (var i = 0; i < 90; i++) i]);

/// A store whose listing is empty, so a drain over it finds no key.
final class _NoWalk extends ForwardingBackend {
  _NoWalk(super.inner);

  @override
  BackendCapabilities get capabilities => inner.capabilities;

  @override
  Stream<ObjectEntry> walk(String prefix, {bool withInfo = false}) =>
      const Stream.empty();
}

void registerChunkShortBodyBattery() {
  final stores = <String, StorageBackend Function()>{
    'memory': InMemoryBackend.new,
    'part store': partStoreBackend,
  };
  for (final MapEntry(key: kind, value: make) in stores.entries) {
    group('an old object whose chunks do not add up, $kind', () {
      late StorageBackend old;
      late StorageBackend current;

      setUp(() async {
        old = make();
        current = make();
        await writeOldK(old, _whole);
      });

      /// Makes the last chunk [length] bytes long; 50 is whole.
      Future<void> lastChunk(int length) =>
          old.write('k__g0__c1', Uint8List(length));

      ChunkedBackendUpgrade undrained() {
        final upgrade = ChunkedBackendUpgrade(
          oldStore: _NoWalk(old),
          current: current,
        );
        addTearDown(upgrade.dispose);
        return upgrade;
      }

      for (final length in [49, 51]) {
        final how = length < 50 ? 'one byte short' : 'one byte long';

        test('every whole read refuses it, $how', () async {
          await lastChunk(length);
          final upgrade = undrained();
          final refused = throwsA(
            isA<CorruptedObjectError>().having((e) => e.key, 'key', 'k'),
          );
          await expectLater(upgrade.read('k'), refused);
          await expectLater(upgrade.readStream('k').drain<void>(), refused);
        }, timeout: t(10));

        test(
          'the drain leaves it in the old layout and says so, $how',
          () async {
            await lastChunk(length);
            final notices = <String>[];
            final upgrade = ChunkedBackendUpgrade(
              oldStore: old,
              current: current,
              onNotice: (notice) => notices.add(notice.message),
            );
            addTearDown(upgrade.dispose);
            await chunkedBackendUpgradeDrained(upgrade);

            expect(await current.exists('k'), isFalse);
            final manifest = await old.head('k__manifest');
            expect(manifest!.metadata, containsPair('totalSize', '90'));
            expect(await old.exists('k__g0__c0'), isTrue);
            expect(await old.exists('k__g0__c1'), isTrue);
            expect(notices.single, contains('1 could not be moved'));
          },
          timeout: t(10),
        );

        test('a copy of it fails and stores nothing, $how', () async {
          await lastChunk(length);
          final upgrade = undrained();
          await expectLater(
            upgrade.copy('k', 'k2'),
            throwsA(isA<CorruptedObjectError>()),
          );
          expect(await upgrade.exists('k2'), isFalse);
          expect(await old.exists('k__manifest'), isTrue);
        }, timeout: t(10));
      }

      test('a whole one is read and moved', () async {
        final upgrade = undrained();
        final streamed = <int>[];
        await upgrade.readStream('k').forEach(streamed.addAll);
        expect(streamed, _whole);

        final next = ChunkedBackendUpgrade(oldStore: old, current: current);
        addTearDown(next.dispose);
        await chunkedBackendUpgradeDrained(next);
        expect(await current.read('k'), _whole);
        expect(await old.exists('k__manifest'), isFalse);
      }, timeout: t(10));
    });

    group('a range of an old object whose chunks do not add up, $kind', () {
      late StorageBackend old;
      late ChunkedBackendUpgrade upgrade;

      setUp(() async {
        old = make();
        upgrade = ChunkedBackendUpgrade(
          oldStore: _NoWalk(old),
          current: make(),
        );
        addTearDown(upgrade.dispose);
      });

      /// Writes `k` as 1.0.0 does: 90 bytes in chunks of 40, 40 and 10, with
      /// chunk [damaged] made [length] bytes long.
      Future<void> writeK({int? damaged, int length = 0}) async {
        for (var i = 0; i < 3; i++) {
          final end = i == 2 ? 90 : (i + 1) * 40;
          await old.write(
            'k__g0__c$i',
            i == damaged
                ? Uint8List(length)
                : Uint8List.sublistView(_whole, i * 40, end),
          );
        }
        await old.write(
          'k__manifest',
          Uint8List(0),
          const WriteOptions(
            metadata: {'generation': '0', 'chunkCount': '3', 'totalSize': '90'},
          ),
        );
      }

      Future<Uint8List> range(int start, int length) =>
          upgrade.readRange('k', start: start, length: length);

      final refused = throwsA(
        isA<CorruptedObjectError>().having((e) => e.key, 'key', 'k'),
      );

      for (final length in [9, 11]) {
        test('a last chunk $length bytes long, where the size asks for 10, is '
            'read as it is, as the older build read it', () async {
          await writeK(damaged: 2, length: length);
          final bytes = [..._whole.sublist(0, 80), ...Uint8List(length)];
          expect(await upgrade.read('k'), bytes);
          expect([
            await for (final piece in upgrade.readStream('k')) ...piece,
          ], bytes);
          expect(await range(2, 5), bytes.sublist(2, 7));
          expect(await range(85, 100), bytes.sublist(85));
          // Before a move the size is the one the manifest states.
          expect((await upgrade.head('k'))!.size, 90);
        }, timeout: t(10));
      }

      for (final length in [0, 41]) {
        test('every range of it is refused, the last chunk $length bytes '
            'long', () async {
          await writeK(damaged: 2, length: length);
          await expectLater(range(85, 5), refused, reason: 'the bad chunk');
          await expectLater(range(2, 5), refused, reason: 'good chunks');
          await expectLater(range(90, 5), refused, reason: 'past the end');
        }, timeout: t(10));
      }

      for (final length in [39, 41]) {
        test('every range of it is refused, the first chunk $length bytes '
            'long', () async {
          await writeK(damaged: 0, length: length);
          await expectLater(range(2, 5), refused);
          await expectLater(range(50, 5), refused);
        }, timeout: t(10));

        test('a range that touches a middle chunk $length bytes long is '
            'refused', () async {
          await writeK(damaged: 1, length: length);
          await expectLater(range(50, 5), refused);
          await expectLater(range(30, 20), refused);
        }, timeout: t(10));
      }

      test('a whole one answers every range', () async {
        await writeK();
        for (var start = 0; start <= 91; start++) {
          for (final length in [0, 1, 39, 40, 41, 100]) {
            final end = (start + length).clamp(0, 90);
            expect(
              await range(start, length),
              start < end ? _whole.sublist(start, end) : isEmpty,
              reason: 'from $start, $length bytes',
            );
          }
        }
      }, timeout: t(20));
    });
  }
}
