import 'dart:typed_data';

import 'package:cellar/src/contract/backend_capabilities.dart';
import 'package:cellar/src/contract/dispose_guard.dart';
import 'package:cellar/src/contract/list_page.dart';
import 'package:cellar/src/contract/object_info.dart';
import 'package:cellar/src/contract/storage_backend.dart';
import 'package:cellar/src/contract/write_options.dart';

/// A store as the opening step of the encryption layer reaches it. Once the
/// door is disposed every call through it throws, so a step that is still
/// running begins no further call of the store.
final class OpeningDoor with DisposeGuard implements StorageBackend {
  /// A door to [_store], which it never disposes.
  OpeningDoor(this._store);
  final StorageBackend _store;

  @override
  String get disposeLabel => 'EncryptedBackend';

  StorageBackend get _open {
    checkNotDisposed();
    return _store;
  }

  /// The store's own. A call through one of them does not pass the door.
  @override
  BackendCapabilities get capabilities => _store.capabilities;

  @override
  Future<void> write(
    String key,
    Uint8List bytes, [
    WriteOptions options = const WriteOptions(),
  ]) async => _open.write(key, bytes, options);

  @override
  Future<void> writeStream(
    String key,
    Stream<List<int>> byteStream, [
    WriteOptions options = const WriteOptions(),
  ]) async => _open.writeStream(key, byteStream, options);

  @override
  Future<Uint8List> read(String key) async => _open.read(key);

  @override
  Stream<List<int>> readStream(String key) => _open.readStream(key);

  @override
  Future<Uint8List> readRange(
    String key, {
    required int start,
    required int length,
  }) async => _open.readRange(key, start: start, length: length);

  @override
  Future<ObjectInfo?> head(String key) async => _open.head(key);

  @override
  Future<bool> exists(String key) async => _open.exists(key);

  @override
  Future<void> delete(String key, {String? ifMatch}) async =>
      _open.delete(key, ifMatch: ifMatch);

  @override
  Future<void> deletePrefix(String prefix) async => _open.deletePrefix(prefix);

  @override
  Stream<ObjectEntry> walk(String prefix, {bool withInfo = false}) =>
      _open.walk(prefix, withInfo: withInfo);

  @override
  Future<ListPage> listPage(
    String prefix, {
    String? cursor,
    required int limit,
    bool withInfo = false,
  }) async =>
      _open.listPage(prefix, cursor: cursor, limit: limit, withInfo: withInfo);

  @override
  Future<void> copy(String sourceKey, String destKey) async =>
      _open.copy(sourceKey, destKey);

  @override
  Future<void> replaceMetadata(
    String key, {
    String? contentType,
    Map<String, String> metadata = const {},
    String? ifMatch,
  }) async => _open.replaceMetadata(
    key,
    contentType: contentType,
    metadata: metadata,
    ifMatch: ifMatch,
  );

  @override
  Future<void> dispose() async => markDisposed();
}
