import 'dart:async';
import 'dart:io' show FileSystemException;

import 'package:cellar/src/backends/file_system/store/store_context.dart';
import 'package:cellar/src/contract/errors.dart';

/// Turns a [FileSystemException] into a [StorageError]; nothing else does.
///
/// Every public method runs its body in [write] or [read], most through
/// `StoreOpening.writing` and `StoreOpening.reading`, which wait for the
/// opening first. A [StorageError] raised inside passes through, and so does
/// anything that is not a [FileSystemException]: an [ArgumentError] or the
/// [StateError] of the dispose guard is a caller's mistake, not a failure of
/// the store.
final class FailureMapping {
  /// Made once by the backend, after the parts it works with.
  FailureMapping({required this._context});
  final StoreContext _context;

  /// Runs [body], a write of the object (or prefix) [key], with its failures
  /// typed: a [StorageFullError] when the system says the disk is full or over
  /// quota, a [KeyTooLongError] for a path it refuses, else a [WriteError].
  Future<T> write<T>(String key, Future<T> Function() body) async {
    try {
      return await body();
    } on FileSystemException catch (error, stack) {
      // A path the system refuses leaves no file: the temp is removed by the
      // write's own cleanup. Empty folders the refused call made stay, as they
      // do after any delete: another write may be about to fill one.
      Error.throwWithStackTrace(
        _context.os.isStoreFull(error)
            ? StorageFullError(key, cause: error)
            : _context.os.isPathTooLong(error)
            ? KeyTooLongError(key, length: key.length)
            : WriteError(key, cause: error),
        stack,
      );
    }
  }

  /// Runs [body], a read of [key], with a failure typed as a [ReadError].
  Future<T> read<T>(String key, Future<T> Function() body) async {
    try {
      return await body();
    } on FileSystemException catch (error, stack) {
      Error.throwWithStackTrace(ReadError(key, cause: error), stack);
    }
  }

  /// [source], a stream that reads the store for [key], with the failure of its
  /// reads typed as in `StoreOpening.reading`, whenever it happens, so an error
  /// in the middle of a stream arrives typed.
  Stream<T> stream<T>(String key, Stream<T> source) async* {
    try {
      // Not `yield*`, which forwards an error without raising it here.
      await for (final item in source) {
        yield item;
      }
    } on FileSystemException catch (error, stack) {
      Error.throwWithStackTrace(ReadError(key, cause: error), stack);
    }
  }
}
