import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/src/rules/key_validation.dart' show isStateKey;

import 'hold.dart';

/// How the next [CountingBackend.writeStream] misbehaves.
enum StreamWriteFault {
  /// Throws a [WriteError] before it listens to the stream.
  beforeListening,

  /// Takes two events of the stream, then throws a [WriteError].
  afterTwoEvents,
}

/// A [ForwardingBackend] that records which of its mutating calls and which of
/// its byte reads ran, and can hold or break the next streamed write.
///
/// Its capabilities are the inner backend's, so a layer over it offers what
/// the store underneath offers.
final class CountingBackend extends ForwardingBackend {
  CountingBackend(super.inner);

  /// The mutating calls that ran, by name: `write`, `writeStream`,
  /// `replaceMetadata`, `copy` and `delete`.
  final List<String> calls = [];

  /// The calls that read bytes, by name: `read`, `readRange`, `readStream`.
  final List<String> reads = [];

  /// The inner head taken right after the latest `writeStream` returned from
  /// the inner backend.
  ObjectInfo? afterWriteStream;

  Hold? _endHold;
  StreamWriteFault? _fault;

  @override
  BackendCapabilities get capabilities => inner.capabilities;

  /// Holds the next [writeStream] open after the inner backend has stored the
  /// object and before the call returns to its caller.
  Hold holdNextWriteStreamEnd() => _endHold = Hold();

  /// Makes the next [writeStream] fail as [fault] says.
  void failNextWriteStream(StreamWriteFault fault) => _fault = fault;

  @override
  Future<void> write(
    String key,
    Uint8List bytes, [
    WriteOptions options = const WriteOptions(),
  ]) {
    if (!isStateKey(key)) calls.add('write');
    return super.write(key, bytes, options);
  }

  @override
  Future<void> writeStream(
    String key,
    Stream<List<int>> byteStream, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    if (!isStateKey(key)) calls.add('writeStream');
    final fault = _fault;
    if (fault != null) {
      _fault = null;
      if (fault == StreamWriteFault.afterTwoEvents) {
        await byteStream.take(2).drain<void>();
      }
      throw WriteError(key, cause: 'injected');
    }
    final hold = _endHold;
    _endHold = null;
    await inner.writeStream(key, byteStream, options);
    afterWriteStream = await inner.head(key);
    if (hold != null) await hold.arrive();
  }

  @override
  Future<void> replaceMetadata(
    String key, {
    String? contentType,
    Map<String, String> metadata = const {},
    String? ifMatch,
  }) {
    if (!isStateKey(key)) calls.add('replaceMetadata');
    return super.replaceMetadata(
      key,
      contentType: contentType,
      metadata: metadata,
      ifMatch: ifMatch,
    );
  }

  @override
  Future<void> copy(String sourceKey, String destKey) {
    if (!isStateKey(sourceKey) && !isStateKey(destKey)) calls.add('copy');
    return super.copy(sourceKey, destKey);
  }

  @override
  Future<void> delete(String key, {String? ifMatch}) {
    if (!isStateKey(key)) calls.add('delete');
    return super.delete(key, ifMatch: ifMatch);
  }

  @override
  Future<Uint8List> read(String key) {
    if (!isStateKey(key)) reads.add('read');
    return super.read(key);
  }

  @override
  Stream<List<int>> readStream(String key) {
    if (!isStateKey(key)) reads.add('readStream');
    return super.readStream(key);
  }

  @override
  Future<Uint8List> readRange(
    String key, {
    required int start,
    required int length,
  }) {
    if (!isStateKey(key)) reads.add('readRange');
    return super.readRange(key, start: start, length: length);
  }
}
