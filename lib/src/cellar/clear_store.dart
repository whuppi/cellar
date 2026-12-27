import 'package:cellar/src/cellar/scope_volumes.dart';
import 'package:cellar/src/cellar/storage_scope.dart';
import 'package:cellar/src/contract/storage_backend.dart';
import 'package:meta/meta.dart';

/// Clears the whole store of [backend] for `Cellar.clearBucket` and
/// `Lifecycle.clearOnOpen` of a cellar with no `keyPrefix`: every object and
/// the whole reserved space, strangers included, when the backend offers
/// `capabilities.clearer`; else the objects and the known volumes. Once
/// [stopped] answers true, no further call of the backend begins.
@internal
Future<void> clearStore(
  StorageBackend backend, {
  bool Function()? stopped,
}) async {
  final clearer = backend.capabilities.clearer;
  if (clearer != null) {
    await clearer.clear();
    return;
  }
  await backend.deletePrefix('');
  if (stopped?.call() ?? false) return;
  await StorageScope(backend).deleteVolumesUnder('', stopped: stopped);
}
