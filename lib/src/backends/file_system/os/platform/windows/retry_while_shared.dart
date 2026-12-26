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
  const longest = Duration(milliseconds: 20);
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
    await Future<void>.delayed(pause);
    pause = pause * 2 > longest ? longest : pause * 2;
  }
}
