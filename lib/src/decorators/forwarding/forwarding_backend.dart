import 'dart:typed_data';

import 'package:cellar/src/core/backend_capabilities.dart';
import 'package:cellar/src/core/dispose_guard.dart';
import 'package:cellar/src/core/list_page.dart';
import 'package:cellar/src/core/materialized_file.dart';
import 'package:cellar/src/core/object_info.dart';
import 'package:cellar/src/core/storage_backend.dart';
import 'package:cellar/src/core/write_options.dart';

/// A [StorageBackend] that forwards every call to [inner]: the base for a
/// decorator of your own.
///
/// Subclass it and override only the methods you change, to count, fail,
/// delay, record or transform; the rest of the contract is already
/// forwarded. A member you override calls [checkNotDisposed] first, as the
/// forwarded ones do. A decorator that changes which keys exist (hides one,
/// renames one) overrides `listPage` as well as `list`: the two are
/// forwarded separately.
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
/// [dispose] never touches [inner]: the code that built the inner backend
/// disposes it, as with every decorator in cellar. It marks this wrapper
/// disposed, and from then on every forwarded member throws [StateError].
class ForwardingBackend with DisposeGuard implements StorageBackend {
  /// Forward every call to [inner].
  ForwardingBackend(this.inner);

  /// The backend every call is forwarded to.
  final StorageBackend inner;

  @override
  String get disposeLabel => 'ForwardingBackend';

  @override
  BackendCapabilities get capabilities => const BackendCapabilities.none();

  @override
  Future<void> write(
    String key,
    Uint8List bytes, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    checkNotDisposed();
    return inner.write(key, bytes, options);
  }

  @override
  Future<void> writeStream(
    String key,
    Stream<List<int>> byteStream, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    checkNotDisposed();
    return inner.writeStream(key, byteStream, options);
  }

  @override
  Stream<List<int>> readStream(String key) {
    checkNotDisposed();
    return inner.readStream(key);
  }

  @override
  Future<Uint8List> read(String key) async {
    checkNotDisposed();
    return inner.read(key);
  }

  @override
  Future<Uint8List> readRange(
    String key, {
    required int start,
    required int length,
  }) async {
    checkNotDisposed();
    return inner.readRange(key, start: start, length: length);
  }

  @override
  Future<ObjectInfo?> head(String key) async {
    checkNotDisposed();
    return inner.head(key);
  }

  @override
  Future<bool> exists(String key) async {
    checkNotDisposed();
    return inner.exists(key);
  }

  @override
  Future<void> delete(String key) async {
    checkNotDisposed();
    return inner.delete(key);
  }

  @override
  Future<void> deletePrefix(String prefix) async {
    checkNotDisposed();
    return inner.deletePrefix(prefix);
  }

  @override
  Future<List<ObjectInfo>> list(String prefix) async {
    checkNotDisposed();
    return inner.list(prefix);
  }

  @override
  Future<ListPage> listPage(
    String prefix, {
    String? cursor,
    required int limit,
  }) async {
    checkNotDisposed();
    return inner.listPage(prefix, cursor: cursor, limit: limit);
  }

  @override
  Future<void> copy(String sourceKey, String destKey) async {
    checkNotDisposed();
    return inner.copy(sourceKey, destKey);
  }

  @override
  Future<void> updateMetadata(
    String key, {
    String? contentType,
    Map<String, String> metadata = const {},
  }) async {
    checkNotDisposed();
    return inner.updateMetadata(
      key,
      contentType: contentType,
      metadata: metadata,
    );
  }

  @override
  Future<MaterializedFile> materialize(
    String key, {
    bool decrypt = true,
    bool exclusive = false,
  }) async {
    checkNotDisposed();
    return inner.materialize(key, decrypt: decrypt, exclusive: exclusive);
  }

  @override
  Future<void> dispose() async {
    markDisposed();
  }
}
