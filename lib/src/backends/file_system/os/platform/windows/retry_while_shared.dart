import 'dart:io' show FileSystemException;

import 'package:cellar/src/backends/file_system/os/platform/windows/win32_calls.dart';
import 'package:cellar/src/backends/file_system/os/platform/windows/win32_numbers.dart';
import 'package:cellar/src/foundation/clock.dart';

/// Runs [open], and runs it again while it fails with one of [codes]; the
/// caller names the set: [win32OpenRefusals] for an open that only reads or
/// writes, [win32ChangeRefusals] for a rename or a delete.
///
/// Windows refuses to open a file for the instant a handle from another
/// program has it without sharing, for example a virus scanner. The refusal
/// says nothing about the file, so the open is tried again after a pause that
/// grows from one millisecond to twenty. After [wait] the last refusal is
/// rethrown. Every other error is thrown at once, and so is a
/// [RenameNotFlushed], whose file has moved already.
Future<T> retryWhileShared<T>(
  Future<T> Function() open, {
  required Set<int> codes,
  Duration wait = const Duration(seconds: 1),
}) async {
  final started = systemClock.monotonic();
  var pause = const Duration(milliseconds: 1);
  while (true) {
    try {
      return await open();
    } on FileSystemException catch (error, stack) {
      if (error is RenameNotFlushed ||
          !codes.contains(error.osError?.errorCode) ||
          systemClock.monotonic() - started >= wait) {
        Error.throwWithStackTrace(error, stack);
      }
    }
    pause = await _after(pause);
  }
}

/// Runs [make], which makes a name, and runs it again while it fails with [code]
/// and [isPending] answers that a folder in its place or on the way is marked for
/// deletion: Windows keeps such a name, and refuses every use of it, until the
/// last handle of another program is closed. The pauses are those of
/// [retryWhileShared]; after [wait] the last refusal is rethrown.
///
/// With no folder pending the refusal is a real one. It is believed at the
/// second time in a row, since the folder can have gone between the refusal and
/// the question.
Future<T> retryWhilePending<T>(
  Future<T> Function() make, {
  required int code,
  required Future<bool> Function() isPending,
  Duration wait = const Duration(seconds: 1),
}) async {
  final started = systemClock.monotonic();
  var pause = const Duration(milliseconds: 1);
  var wasReal = false;
  while (true) {
    try {
      return await make();
    } on FileSystemException catch (error, stack) {
      if (error.osError?.errorCode != code ||
          systemClock.monotonic() - started >= wait) {
        Error.throwWithStackTrace(error, stack);
      }
      final isReal = !await isPending();
      if (isReal && wasReal) Error.throwWithStackTrace(error, stack);
      wasReal = isReal;
      if (isReal) continue;
    }
    pause = await _after(pause);
  }
}

/// Waits [pause], and answers the next one: twice as long, up to twenty
/// milliseconds.
Future<Duration> _after(Duration pause) async {
  const longest = Duration(milliseconds: 20);
  await Future<void>.delayed(pause);
  return pause * 2 > longest ? longest : pause * 2;
}
