import 'package:cellar/src/cellar/storage_roots.dart';
import 'package:cellar/src/core/durability.dart';
import 'package:cellar/src/core/storage_backend.dart';

/// Stub — should never be reached. Conditional imports resolve to
/// native or web before this is used.
Future<StorageBackend> initBackendForBucket({
  required String name,
  required String bucket,
  required bool purgeable,
  bool excludeFromBackup = false,
  Durability durability = Durability.relaxed,
  bool checksum = false,
  bool verifyReads = false,
  StorageRoots? roots,
  void Function(String message)? onNotice,
  Duration? heldStoreWait,
}) {
  throw UnsupportedError('Platform not supported');
}

/// Stub — should never be reached, as [initBackendForBucket].
Future<StorageBackend?> initPlaintextBackend({
  required String root,
  required String bucket,
  void Function(String message)? onNotice,
}) {
  throw UnsupportedError('Platform not supported');
}

/// Fallback stub — throws on platforms with neither `dart:io` nor
/// `dart:js_interop`.
Future<StorageBackend> initDefaultBackend({
  required String name,
  StorageRoots? roots,
  void Function(String message)? onNotice,
}) {
  throw UnsupportedError('Platform not supported');
}
