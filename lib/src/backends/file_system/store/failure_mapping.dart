import 'dart:async';
import 'dart:io' show FileSystemException;

import 'package:cellar/src/backends/file_system/os/store_lock.dart'
    show WriterAtWork;
import 'package:cellar/src/backends/file_system/store/store_context.dart';
import 'package:cellar/src/contract/errors.dart';

/// The error of a store that [error] kept from opening for a call on [key]: a
/// [StorageFullError] when [isFull], the system's word that the disk is full or
/// over quota, else a [StoreOpenError] with the system's words.
StorageError openFailureOf(
  String key,
  FileSystemException error, {
  required bool isFull,
}) {
  if (isFull) return StorageFullError(key, cause: error);
  // The text begins with the name of the exception's own class.
  final text = '$error';
  final named = text.indexOf(': ');
  return StoreOpenError(
    key: key,
    causeName: named < 0 ? null : text.substring(0, named),
    causeMessage: named < 0 ? text : text.substring(named + 2),
    cause: error,
  );
}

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

  /// Runs [body], the opening of the store, with a failure typed by
  /// [openFailureOf]. No call is named yet: `StoreOpening.ready` names it.
  Future<T> opening<T>(Future<T> Function() body) async {
    try {
      return await body();
    } on FileSystemException catch (error, stack) {
      Error.throwWithStackTrace(
        openFailureOf('', error, isFull: _context.os.isStoreFull(error)),
        stack,
      );
    }
  }

  /// Runs [body], a write of the object (or prefix) [key], with its failures
  /// typed: a [StorageFullError] when the system says the disk is full or over
  /// quota, a [KeyTooLongError] for a path it refuses, a [WriteBusyError] when
  /// another writer was in the way, else a [WriteError].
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
            : error is WriterAtWork
            ? WriteBusyError(key, cause: error)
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
  /// in the middle of a stream arrives typed. When it fails before its first
  /// item, [onUnread], when given, is asked first and may throw the error that says why.
  Stream<T> stream<T>(
    String key,
    Stream<T> source, {
    Future<void> Function()? onUnread,
  }) async* {
    var begun = false;
    try {
      // Not `yield*`, which forwards an error without raising it here.
      await for (final item in source) {
        begun = true;
        yield item;
      }
    } on FileSystemException catch (error, stack) {
      if (!begun && onUnread != null) await read(key, onUnread);
      Error.throwWithStackTrace(ReadError(key, cause: error), stack);
    }
  }
}
