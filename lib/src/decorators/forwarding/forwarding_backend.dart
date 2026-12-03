import 'dart:typed_data';

import 'package:cellar/src/core/backend_capabilities.dart';
import 'package:cellar/src/core/materialized_file.dart';
import 'package:cellar/src/core/object_info.dart';
import 'package:cellar/src/core/storage_backend.dart';
import 'package:cellar/src/core/write_options.dart';

/// A [StorageBackend] that forwards every call to [inner]: the base for a
/// decorator of your own.
///
/// Subclass it and override only the methods you change, to count, fail,
/// delay, record or transform; the rest of the 13-method contract is
/// already forwarded.
///
/// ## Capabilities
///
/// [capabilities] is [BackendCapabilities.none], whatever [inner] offers: a
/// decorator that does not understand a capability must not offer it, since
/// it may change what the capability's caller relies on. Override
/// [capabilities] to pass one through, building the value from
/// `inner.capabilities` with the full constructor so that a capability added
/// to cellar later stops your decorator from compiling until you decide.
///
/// ## Disposal
///
/// [dispose] disposes [inner].
class ForwardingBackend implements StorageBackend {
  /// Forward every call to [inner].
  ForwardingBackend(this.inner);

  /// The backend every call is forwarded to.
  final StorageBackend inner;

  @override
  BackendCapabilities get capabilities => const BackendCapabilities.none();

  @override
  Future<void> write(
    String key,
    Uint8List bytes, [
    WriteOptions options = const WriteOptions(),
  ]) => inner.write(key, bytes, options);

  @override
  Future<void> writeStream(
    String key,
    Stream<List<int>> byteStream, [
    WriteOptions options = const WriteOptions(),
  ]) => inner.writeStream(key, byteStream, options);

  @override
  Stream<List<int>> readStream(String key) => inner.readStream(key);

  @override
  Future<Uint8List> read(String key) => inner.read(key);

  @override
  Future<Uint8List> readRange(
    String key, {
    required int start,
    required int length,
  }) => inner.readRange(key, start: start, length: length);

  @override
  Future<ObjectInfo?> head(String key) => inner.head(key);

  @override
  Future<bool> exists(String key) => inner.exists(key);

  @override
  Future<void> delete(String key) => inner.delete(key);

  @override
  Future<void> deletePrefix(String prefix) => inner.deletePrefix(prefix);

  @override
  Future<List<ObjectInfo>> list(String prefix) => inner.list(prefix);

  @override
  Future<void> copy(String sourceKey, String destKey) =>
      inner.copy(sourceKey, destKey);

  @override
  Future<void> updateMetadata(
    String key, {
    String? contentType,
    Map<String, String> metadata = const {},
  }) => inner.updateMetadata(key, contentType: contentType, metadata: metadata);

  @override
  Future<MaterializedFile> materialize(
    String key, {
    bool decrypt = true,
    bool exclusive = false,
  }) => inner.materialize(key, decrypt: decrypt, exclusive: exclusive);

  @override
  Future<void> dispose() => inner.dispose();
}
