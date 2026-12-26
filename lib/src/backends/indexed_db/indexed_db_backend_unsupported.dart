// Stub for IndexedDbBackend on platforms without dart:js_interop
// (native VM tests, native production builds). Conditional imports
// resolve to the real implementation on web.
//
// The constructor throws, so the stub is observable as "wrong platform" the
// moment you try to instantiate it; every method on it also throws.

import 'dart:typed_data';

import 'package:cellar/src/contract/backend_capabilities.dart';
import 'package:cellar/src/contract/capabilities/leftover_sweeper.dart';
import 'package:cellar/src/contract/capabilities/object_materializer.dart';
import 'package:cellar/src/contract/capabilities/store_clearer.dart';
import 'package:cellar/src/contract/dispose_guard.dart';
import 'package:cellar/src/contract/durability.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/list_page.dart';
import 'package:cellar/src/contract/materialized_object.dart';
import 'package:cellar/src/contract/object_info.dart';
import 'package:cellar/src/contract/storage_backend.dart';
import 'package:cellar/src/contract/storage_notice.dart';
import 'package:cellar/src/contract/write_options.dart';
import 'package:cellar/src/foundation/clock.dart';
import 'package:meta/meta.dart';

/// The stub of [indexedDbBackendWithSeams] of the browser library: it throws
/// what the constructor throws, since no clock is observable here.
@visibleForTesting
IndexedDbBackend indexedDbBackendWithSeams({
  required String databaseName,
  Durability durability = Durability.relaxed,
  bool checksum = false,
  bool verifyReads = false,
  void Function(StorageNotice notice)? onNotice,
  Clock? clock,
  Duration? heldStoreWait = const Duration(seconds: 10),
}) => IndexedDbBackend(
  databaseName: databaseName,
  durability: durability,
  checksum: checksum,
  verifyReads: verifyReads,
  onNotice: onNotice,
  heldStoreWait: heldStoreWait,
);

/// Native stub for the web-only IndexedDB backend — constructor throws.
final class IndexedDbBackend
    with DisposeGuard
    implements
        StorageBackend,
        ObjectMaterializer,
        LeftoverSweeper,
        StoreClearer {
  /// Throws [UnsupportedError]: IndexedDB requires a browser.
  factory IndexedDbBackend({
    required String databaseName,
    Durability durability = Durability.relaxed,
    bool checksum = false,
    bool verifyReads = false,
    void Function(StorageNotice notice)? onNotice,
    Duration? heldStoreWait = const Duration(seconds: 10),
  }) {
    throw UnsupportedError(
      'IndexedDbBackend("$databaseName", durability: ${durability.name}, '
      'checksum: $checksum, verifyReads: $verifyReads, '
      'onNotice: ${onNotice == null ? 'none' : 'set'}, '
      'heldStoreWait: $heldStoreWait) requires dart:js_interop and is web-only. '
      'On native, construct a Cellar with the default constructor — it '
      'selects the correct backend automatically — or use FileSystemBackend '
      'directly from backend.dart.',
    );
  }

  /// The web variant's test switch for Blob handles. Never read on native.
  static bool get handlesInBlobs => false;

  /// Changes nothing here.
  static set handlesInBlobs(bool value) {}

  Never _webOnly() => throw UnsupportedError('IndexedDbBackend is web-only.');

  @override
  BackendCapabilities get capabilities => _webOnly();

  /// The label the dispose error names.
  @override
  String get disposeLabel => 'IndexedDbBackend';

  @override
  Future<MaterializedUri> materialize(
    String key, {
    bool decrypt = true,
    bool privateCopy = false,
  }) => _webOnly();

  @override
  Future<MaterializedUri> materializeStream(
    Stream<List<int>> stream, {
    required String key,
  }) => _webOnly();

  @override
  Future<void> sweep({DateTime? deletionNow}) => _webOnly();

  @override
  Future<void> write(
    String key,
    Uint8List bytes, [
    WriteOptions options = const WriteOptions(),
  ]) => _webOnly();

  @override
  Future<void> writeStream(
    String key,
    Stream<List<int>> byteStream, [
    WriteOptions options = const WriteOptions(),
  ]) => _webOnly();

  @override
  Stream<List<int>> readStream(String key) => _webOnly();

  @override
  Future<Uint8List> read(String key) => _webOnly();

  @override
  Future<Uint8List> readRange(
    String key, {
    required int start,
    required int length,
  }) => _webOnly();

  @override
  Future<ObjectInfo?> head(String key) => _webOnly();

  @override
  Future<bool> exists(String key) => _webOnly();

  @override
  Future<void> delete(String key, {String? ifMatch}) => _webOnly();

  @override
  Future<void> deletePrefix(String prefix) => _webOnly();

  @override
  Future<ListPage> listPage(
    String prefix, {
    String? cursor,
    required int limit,
    bool withInfo = false,
  }) => _webOnly();

  @override
  Stream<ObjectEntry> walk(String prefix, {bool withInfo = false}) =>
      _webOnly();

  @override
  Future<void> copy(String sourceKey, String destKey) => _webOnly();

  @override
  Future<void> replaceMetadata(
    String key, {
    String? contentType,
    Map<String, String> metadata = const {},
    String? ifMatch,
  }) => _webOnly();

  @override
  Future<void> clear() => _webOnly();

  @override
  Future<void> dispose() => _webOnly();
}

/// Throws [UnsupportedError]: a read failure is mapped by the web backend.
ReadError mapReadFailure(String key, Object? failure) =>
    throw UnsupportedError('IndexedDbBackend is web-only.');

/// Throws [UnsupportedError]: a write failure is mapped by the web backend.
WriteError mapWriteFailure(String key, Object? failure) =>
    throw UnsupportedError('IndexedDbBackend is web-only.');
