/// A sweep of a layer that a dispose overtakes. A layer's sweep runs in steps,
/// and each step calls a store of the layer: once the dispose has begun, the
/// step under way ends and no further one starts. Platform-blind.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:test/test.dart';

import '../harness/hold.dart';
import '../harness/in_memory_backend.dart';
import '../harness/step_log.dart';
import '../harness/test_encryption.dart';

const _bound = Duration(seconds: 5);

/// What a plaintext store must offer, which no test here asks for anything.
final class _NoHandles implements ObjectMaterializer {
  @override
  dynamic noSuchMethod(Invocation call) =>
      throw StateError('no test here makes a handle');
}

/// A store whose sweeps are counted, and held while [hold] is set. Its writes
/// are held while [writes] is.
final class _Swept extends ForwardingBackend implements LeftoverSweeper {
  _Swept({this.hold, this.writes}) : super(InMemoryBackend());

  final Hold? hold;
  final Hold? writes;
  int sweeps = 0;

  @override
  BackendCapabilities get capabilities => _capabilities;

  late final BackendCapabilities _capabilities = BackendCapabilities(
    volumes: null,
    mover: null,
    storedBytes: null,
    conditions: true,
    encryption: false,
    otherWriters: null,
    verifier: null,
    materializer: _NoHandles(),
    persistence: null,
    leftovers: this,
    ageStamps: null,
    clearer: null,
    keyLocks: null,
    storeAccess: null,
  );

  @override
  Future<void> sweep({DateTime? deletionNow}) async {
    sweeps++;
    await hold?.arrive();
  }

  @override
  Future<void> writeStream(
    String key,
    Stream<List<int>> byteStream, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    await writes?.arrive();
    await super.writeStream(key, byteStream, options);
  }
}

/// Registers the group.
void runLayerSweepDisposeBattery() {
  group('a sweep of a layer that a dispose overtakes', () {
    test(
      'encryption: the plaintext store is not swept after the inner one',
      () async {
        final inner = _Swept(hold: Hold());
        final plaintext = _Swept();
        final layer = encryptedOver(inner, plaintextStore: plaintext);
        final sweep = layer.capabilities.leftovers!.sweep();
        await inner.hold!.reached.boundedStep(_bound, 'the inner store sweeps');
        await layer.dispose();
        inner.hold!.release();
        await sweep.boundedStep(_bound, 'the sweep ends');
        expect(plaintext.sweeps, 0, reason: 'a sweep begun after the dispose');
      },
    );

    test('the upgrade of a chunk store: the current store is not swept after '
        'the drain', () async {
      final old = InMemoryBackend();
      await old.write('k__g0__c0', Uint8List.fromList([1, 2, 3, 4]));
      await old.write(
        'k__manifest',
        Uint8List(0),
        const WriteOptions(
          metadata: {'generation': '0', 'chunkCount': '1', 'totalSize': '4'},
        ),
      );
      final current = _Swept(writes: Hold());
      final layer = ChunkedBackendUpgrade(oldStore: old, current: current);
      final sweep = layer.capabilities.leftovers!.sweep();
      await current.writes!.reached.boundedStep(_bound, 'the drain writes');
      final disposed = layer.dispose();
      current.writes!.release();
      await disposed.boundedStep(_bound, 'the dispose ends');
      await sweep.boundedStep(_bound, 'the sweep ends');
      expect(current.sweeps, 0, reason: 'a sweep begun after the dispose');
    });
  });
}
