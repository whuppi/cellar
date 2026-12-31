/// The flush of macOS and iOS: `fsync` of each path, then one call to the
/// device, which the requests that wait for the disk together share.
library;

import 'dart:io' show FileSystemException;

import 'package:cellar/src/backends/file_system/os/grouped_flush.dart';
import 'package:cellar/src/backends/file_system/os/helper_isolate.dart';
import 'package:cellar/src/backends/file_system/os/shared/darwin/xnu_fcntl_sync.dart';
import 'package:cellar/src/backends/file_system/os/shared/unix/unix_errno.dart';
import 'package:cellar/src/backends/file_system/os/shared/unix/unix_sync.dart';
import 'package:cellar/src/contract/durability.dart';

/// One request: paths whose data and entries must reach the disk to its level.
typedef FlushJob = ({List<String> files, List<String> folders, UnixSync level});

/// Why a call to a device failed: what to say, and the error number.
typedef LevelFailure = ({String message, int code});

/// The system's calls a group is made of. The helper isolate makes them, so an
/// implementation can be sent to it.
abstract interface class AppleFlushCalls {
  /// Opens the file or folder at [path] for reading, and answers its number.
  int open(String path);

  /// `fsync` of the open [descriptor].
  void fsync(int descriptor, String path);

  /// The device the open [descriptor] is on.
  int deviceOf(int descriptor, String path);

  /// The call of [level] on the open [descriptor], see [syncDescriptor]; null
  /// when it succeeded.
  LevelFailure? sync(int descriptor, UnixSync level);

  /// Closes [descriptor].
  void close(int descriptor);
}

/// The flushes of one helper isolate. Every store of this isolate has a port of
/// its own for each bucket and they all flush on one helper, so the group is
/// the helper's.
final class AppleFlush {
  /// Flushes made on [helper] by [calls].
  AppleFlush(
    HelperIsolate helper, {
    AppleFlushCalls calls = const XnuFlushCalls(),
  }) : _group = GroupedFlush((jobs) => helper.run(_groupCall(jobs, calls)));

  /// The one of [helper].
  static AppleFlush of(HelperIsolate helper) =>
      _of[helper] ??= AppleFlush(helper);

  static final Expando<AppleFlush> _of = Expando();

  final GroupedFlush<FlushJob> _group;

  /// Makes the data of [files], then the entries of [folders], reach the disk to
  /// [level]. Throws [FileSystemException] naming a path of this request and the
  /// call. A failed flush is never retried: after one, the kernel may have
  /// dropped the data it could not write.
  Future<void> flush({
    required List<String> files,
    required List<String> folders,
    required Durability level,
  }) async {
    if (files.isEmpty && folders.isEmpty) return;
    await _group.add((
      files: files,
      folders: folders,
      level: level == Durability.strict
          ? UnixSync.fullFsync
          : UnixSync.barrierFsync,
    ));
  }
}

/// The closure given to the helper, made where nothing but what it needs is in
/// reach: a closure that carried the helper could not be sent to it.
List<FileSystemException?> Function() _groupCall(
  List<FlushJob> jobs,
  AppleFlushCalls calls,
) =>
    () => flushGroupNow(jobs, calls);

/// Flushes [jobs] as one group, and answers the failure of each, or null.
///
/// Each path is opened and given to `fsync`; the last descriptor of each device
/// stays open, and one level call on it then covers all that the device was
/// given before. A path that fails fails its own job alone, and nothing of that
/// job is flushed after it.
///
/// A device gets the strongest level that a job of this group asked of it, so a
/// job at `relaxed` waits for a full flush only beside one at `strict`. A level
/// call that fails fails every job on that device, with no second call: what the
/// disk could not write may be lost, whoever gave it. One failure is another
/// thing: where the filesystem says that it has no full flush
/// ([fullUnsupportedErrnos]), it has flushed nothing and dropped nothing. The
/// jobs at `strict` fail with that answer, and the others get their barrier,
/// which is the first call made for them and no retry of a flush.
List<FileSystemException?> flushGroupNow(
  List<FlushJob> jobs,
  AppleFlushCalls calls,
) {
  final failures = List<FileSystemException?>.filled(jobs.length, null);
  final devices = <int, _Device>{};
  try {
    for (final (i, job) in jobs.indexed) {
      final paths = [...job.files, ...job.folders];
      for (final (at, path) in paths.indexed) {
        int? opened;
        try {
          final descriptor = opened = calls.open(path);
          // The group's last path needs no `fsync` of its own: its device's
          // level call comes next, on this descriptor, and begins with one.
          final last = i == jobs.length - 1 && at == paths.length - 1;
          if (!last) calls.fsync(descriptor, path);
          final device = devices[calls.deviceOf(descriptor, path)] ??=
              _Device();
          if (device.descriptor case final before?) calls.close(before);
          device
            ..descriptor = descriptor
            ..lastPaths[i] = path;
        } on FileSystemException catch (error) {
          if (opened != null) calls.close(opened);
          failures[i] = error;
          break;
        }
      }
    }
    for (final device in devices.values) {
      _syncDevice(device, jobs, failures, calls);
    }
  } finally {
    for (final device in devices.values) {
      if (device.descriptor case final open?) calls.close(open);
    }
  }
  return failures;
}

void _syncDevice(
  _Device device,
  List<FlushJob> jobs,
  List<FileSystemException?> failures,
  AppleFlushCalls calls,
) {
  List<int> waitingAt(UnixSync level) => [
    for (final i in device.lastPaths.keys)
      if (failures[i] == null && jobs[i].level == level) i,
  ];
  void fail(List<int> which, LevelFailure failure) {
    for (final i in which) {
      failures[i] = posixFailure(
        failure.message,
        device.lastPaths[i]!,
        failure.code,
      );
    }
  }

  final strict = waitingAt(UnixSync.fullFsync);
  final relaxed = waitingAt(UnixSync.barrierFsync);
  final descriptor = device.descriptor!;
  if (strict.isNotEmpty) {
    final failure = calls.sync(descriptor, UnixSync.fullFsync);
    if (failure == null) return;
    fail(strict, failure);
    if (!fullUnsupportedErrnos.contains(failure.code)) {
      return fail(relaxed, failure);
    }
  }
  if (relaxed.isEmpty) return;
  final failure = calls.sync(descriptor, UnixSync.barrierFsync);
  if (failure != null) fail(relaxed, failure);
}

/// One device of a group.
final class _Device {
  /// The last path's descriptor, kept open for the level call.
  int? descriptor;

  /// The jobs with a path here, and the last of those paths.
  final Map<int, String> lastPaths = {};
}
