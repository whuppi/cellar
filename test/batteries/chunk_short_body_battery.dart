/// An old object whose chunks do not add up to the size its manifest names is
/// refused by every whole read, and stays where it is: the sign of the damage
/// is the manifest, and a copy of what is left would lose it.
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
              onNotice: notices.add,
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
  }
}
