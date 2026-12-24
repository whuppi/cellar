import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/src/foundation/event_loop/event_loop.dart';

/// A store that lets a seeded number of event-loop turns pass before and after
/// each call, so two instances over it interleave differently for each seed.
/// Keys in [stuck] cannot be written: a write answers `KeyConflictError`, as a
/// store does for a key that another object's name blocks.
final class SeededDelayStore extends ForwardingBackend {
  SeededDelayStore(super.inner, this._random, {this.stuck = const {}});

  final Random _random;

  /// The keys whose writes are refused.
  final Set<String> stuck;

  @override
  BackendCapabilities get capabilities => inner.capabilities;

  Future<void> _wait() async {
    for (var i = _random.nextInt(8); i > 0; i--) {
      await eventLoopTurn();
    }
  }

  void _refuse(String key) {
    if (stuck.contains(key)) throw KeyConflictError(key, conflictsWith: key);
  }

  @override
  Future<ObjectInfo?> head(String key) async {
    await _wait();
    final info = await inner.head(key);
    await _wait();
    return info;
  }

  @override
  Future<Uint8List> read(String key) async {
    await _wait();
    final bytes = await inner.read(key);
    await _wait();
    return bytes;
  }

  @override
  Future<Uint8List> readRange(
    String key, {
    required int start,
    required int length,
  }) async {
    await _wait();
    final bytes = await inner.readRange(key, start: start, length: length);
    await _wait();
    return bytes;
  }

  @override
  Stream<List<int>> readStream(String key) async* {
    await _wait();
    await for (final chunk in inner.readStream(key)) {
      yield chunk;
      await _wait();
    }
  }

  @override
  Future<void> write(
    String key,
    Uint8List bytes, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    _refuse(key);
    await _wait();
    await inner.write(key, bytes, options);
    await _wait();
  }

  @override
  Future<void> writeStream(
    String key,
    Stream<List<int>> byteStream, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    _refuse(key);
    await _wait();
    await inner.writeStream(key, byteStream, options);
    await _wait();
  }

  @override
  Future<void> delete(String key, {String? ifMatch}) async {
    await _wait();
    await inner.delete(key, ifMatch: ifMatch);
    await _wait();
  }

  @override
  Future<void> replaceMetadata(
    String key, {
    String? contentType,
    Map<String, String> metadata = const {},
    String? ifMatch,
  }) async {
    await _wait();
    await inner.replaceMetadata(
      key,
      contentType: contentType,
      metadata: metadata,
      ifMatch: ifMatch,
    );
    await _wait();
  }

  @override
  Stream<ObjectEntry> walk(String prefix, {bool withInfo = false}) async* {
    await _wait();
    yield* inner.walk(prefix, withInfo: withInfo);
  }
}
