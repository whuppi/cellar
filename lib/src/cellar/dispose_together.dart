import 'package:cellar/src/contract/storage_backend.dart';

/// What a dispose failed with.
typedef DisposeFailure = ({Object error, StackTrace stack});

/// What [close] failed with, or null.
Future<DisposeFailure?> failureOf(Future<void> Function() close) async {
  try {
    await close();
    return null;
  } catch (error, stack) {
    return (error: error, stack: stack);
  }
}

/// Disposes [backends] side by side, so the wait is that of the slowest. One
/// that is given twice is disposed once. Answers what each failed with, in the
/// order given: a failure stops no other.
Future<List<DisposeFailure?>> disposeTogether(
  Iterable<StorageBackend> backends,
) => Future.wait([
  for (final backend in Set<StorageBackend>.identity()..addAll(backends))
    failureOf(backend.dispose),
]);
