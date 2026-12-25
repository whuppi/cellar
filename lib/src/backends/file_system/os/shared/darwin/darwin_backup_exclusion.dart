/// The backup exclusion of iOS and macOS: the raw extended attribute
/// `com.apple.metadata:com_apple_backup_excludeItem`, with the value each
/// system's own property layer writes, read back through that layer
/// (`NSURLIsExcludedFromBackupKey`, `CFURLSetResourcePropertyForKey` with
/// `kCFURLIsExcludedFromBackupKey`).
///
/// Cellar writes and removes the exclusion on the raw attribute only, and reads
/// it through the property layer, the system's own answer whether a folder is
/// excluded ([DarwinBackupExclusion.removeOwnExclusion] says why). The call
/// takes milliseconds, where starting `tmutil` took one to eleven seconds.
///
/// The property names no owner, so cellar also marks each folder it excludes
/// with an attribute of its own ([DarwinBackupExclusion.ownMark]). Taking the
/// exclusion off is done only for a folder that carries the mark, and the mark
/// goes with it. An exclusion found on a folder without the mark is taken over
/// once per folder by the filesystem store's schema rung
/// ([DarwinBackupExclusion.takeOverBackupExclusion]).
library;

import 'dart:ffi';
import 'dart:io' show FileSystemException;
import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/helper_isolate.dart' as io;
import 'package:cellar/src/backends/file_system/os/shared/darwin/xnu_numbers.dart';
import 'package:cellar/src/backends/file_system/os/shared/unix/unix_errno.dart'
    show posixFailure;
import 'package:cellar/src/backends/file_system/os/shared/darwin/core_foundation_calls.dart';
import 'package:cellar/src/backends/file_system/os/shared/darwin/xattr_calls.dart';
import 'package:ffi/ffi.dart';
import 'package:meta/meta.dart';

/// Sets, reads and takes off the backup exclusion of a folder through
/// CoreFoundation, and keeps the attributes that say what cellar did to it.
mixin DarwinBackupExclusion on FileSystemOs {
  /// The attribute a folder carries when cellar set its exclusion. A folder
  /// without it was excluded by someone else, and cellar leaves it so, unless
  /// the store's schema rung took it over (see [takeOverBackupExclusion]).
  static const String ownMark = 'cellar.excluded_from_backup';

  /// The attribute a folder carries from its first open, so the takeover runs
  /// once per folder.
  static const String _openedAttribute = 'cellar.opened';

  /// The value this system's property layer writes to the exclusion attribute.
  List<int> get exclusionValue;

  /// The attribute the exclusion is stored in, as `tmutil addexclusion` writes
  /// it.
  static const String _exclusionAttribute =
      'com.apple.metadata:com_apple_backup_excludeItem';

  @override
  Future<bool> excludeFromBackup(String directoryPath) async {
    if (await isExcludedFromBackup(directoryPath)) {
      // An exclusion already on the folder becomes cellar's once it is marked.
      // When the mark cannot be set the folder stays excluded, and the next
      // open with true tries again.
      if (!await _hasAttribute(directoryPath, ownMark)) {
        await _setAttribute(directoryPath, ownMark);
      }
      return true;
    }
    // The mark goes on first: an exclusion without a mark could never be taken
    // off, and a mark without an exclusion does nothing.
    if (!await _setAttribute(directoryPath, ownMark)) return false;
    if (await _setExclusionFailure(directoryPath) == null) return true;
    await _removeAttributeFailure(directoryPath, ownMark);
    return false;
  }

  /// Marks an exclusion already on [directoryPath] as cellar's, once per
  /// folder: a folder without the opened attribute is opened for the first
  /// time, and an exclusion with no mark is taken over and marked. Run by the
  /// filesystem schema rung on open. Throws [FileSystemException] when an
  /// attribute cannot be set, leaving the takeover to be tried again on the
  /// next open.
  @override
  Future<void> takeOverBackupExclusion(String directoryPath) async {
    if (await _hasAttribute(directoryPath, _openedAttribute)) return;
    if (!await _hasAttribute(directoryPath, ownMark) &&
        await isExcludedFromBackup(directoryPath)) {
      final failure = await _setAttributeFailure(directoryPath, ownMark);
      if (failure != null) throw failure;
    }
    final failure = await _setAttributeFailure(directoryPath, _openedAttribute);
    if (failure != null) throw failure;
  }

  /// Sets the exclusion through the property layer, as another app does. Cellar
  /// never calls this for its own exclusion ([excludeFromBackup] writes the raw
  /// attribute), and never takes an unmarked exclusion off.
  Future<bool> setExclusion(String directoryPath) =>
      io.helperIsolate.run(() => _setExclusionNative(directoryPath));

  /// Takes off the exclusion cellar set on a folder, and the mark with it.
  /// A folder without the mark is left as it is, so an exclusion set by the
  /// app or the user stays.
  ///
  /// The exclusion comes off with `removexattr` by name, which removes any
  /// value, so an exclusion written by cellar 1.x or the property layer still
  /// comes off. Cellar never writes the exclusion through
  /// `CFURLSetResourcePropertyForKey`: on macOS the property layer re-applied
  /// an exclusion it had written after the raw attribute was removed in 1,240
  /// of 20,000 tries within 200 ms, while a raw write did so in 0 of 20,000;
  /// on the iOS 27.2 simulator the property layer did so in 0 of 5,000 and a
  /// raw write in 0 of 5,000. So cellar writes and removes its exclusion on
  /// the raw attribute only, with the value that system's property layer
  /// writes; a write through the property layer is never cellar's own.
  @override
  Future<void> removeOwnExclusion(String directoryPath) async {
    if (!await _hasAttribute(directoryPath, ownMark)) return;
    // The exclusion goes first: a crash between the two leaves a mark on a
    // folder that is backed up, which the next open takes off. The other order
    // would leave an exclusion that nothing marks.
    final exclusionFailure = await _removeAttributeFailure(
      directoryPath,
      _exclusionAttribute,
    );
    if (exclusionFailure != null) throw exclusionFailure;
    final markFailure = await _removeAttributeFailure(directoryPath, ownMark);
    if (markFailure != null) throw markFailure;
  }

  /// The raw bytes of [name] on [directoryPath], or null when it is absent;
  /// for tests that pin the system's encoding and read cellar's mark.
  @visibleForTesting
  Future<Uint8List?> readRawAttribute(String directoryPath, String name) =>
      io.helperIsolate.run(() => _readRawAttributeNative(directoryPath, name));

  /// Sets [name] on [directoryPath] to [bytes]; for tests that plant a folder's
  /// exclusion as cellar 1.x left it or as another app sets it.
  @visibleForTesting
  Future<bool> writeRawAttribute(
    String directoryPath,
    String name,
    List<int> bytes,
  ) => io.helperIsolate.run(
    () => _writeRawAttributeNative(directoryPath, name, bytes),
  );

  /// Read the exclusion state back through the system's own resource
  /// layer — the observation half of the mechanism. It reads cellar's raw
  /// attribute as excluded on both systems (20,000 of 20,000 on macOS, 5,000
  /// of 5,000 on the iOS 27.2 simulator).
  Future<bool> isExcludedFromBackup(String directoryPath) =>
      io.helperIsolate.run(() => _isExcludedNative(directoryPath));

  /// Whether the attribute [name] is on [directoryPath].
  Future<bool> _hasAttribute(String directoryPath, String name) =>
      io.helperIsolate.run(() => _hasAttributeNative(directoryPath, name));

  /// Sets the attribute [name] on [directoryPath]; false when it could not be
  /// set.
  Future<bool> _setAttribute(String directoryPath, String name) async =>
      await _setAttributeFailure(directoryPath, name) == null;

  /// The failure of setting [name] on [directoryPath], or null when it was set.
  Future<FileSystemException?> _setAttributeFailure(
    String directoryPath,
    String name,
  ) => io.helperIsolate.run(
    () => _setAttributeFailureNative(directoryPath, name),
  );

  /// Writes [_exclusionAttribute] with this system's property-layer value;
  /// null on success, else the failure. Never through the property layer: see
  /// [removeOwnExclusion] for the measured race.
  Future<FileSystemException?> _setExclusionFailure(String directoryPath) {
    final value = exclusionValue;
    return io.helperIsolate.run(
      () => _setExclusionFailureNative(directoryPath, value),
    );
  }

  /// The failure of removing [name] from [directoryPath], or null when it was
  /// removed or was not there.
  Future<FileSystemException?> _removeAttributeFailure(
    String directoryPath,
    String name,
  ) => io.helperIsolate.run(
    () => _removeAttributeFailureNative(directoryPath, name),
  );
}

bool _hasAttributeNative(String path, String name) {
  final pathPtr = path.toNativeUtf8();
  final namePtr = name.toNativeUtf8();
  try {
    return getXattr(pathPtr.cast(), namePtr.cast(), nullptr, 0, 0, 0) >= 0;
  } finally {
    calloc
      ..free(pathPtr)
      ..free(namePtr);
  }
}

FileSystemException? _setAttributeFailureNative(String path, String name) {
  final pathPtr = path.toNativeUtf8();
  final namePtr = name.toNativeUtf8();
  try {
    if (setXattr(pathPtr.cast(), namePtr.cast(), nullptr, 0, 0, 0) == 0) {
      return null;
    }
    return posixFailure('setxattr($name) failed', path, xnuNumbers.errno());
  } finally {
    calloc
      ..free(pathPtr)
      ..free(namePtr);
  }
}

FileSystemException? _setExclusionFailureNative(String path, List<int> value) {
  final pathPtr = path.toNativeUtf8();
  final namePtr = DarwinBackupExclusion._exclusionAttribute.toNativeUtf8();
  final buf = calloc<Uint8>(value.isEmpty ? 1 : value.length);
  try {
    buf.asTypedList(value.length).setAll(0, value);
    if (setXattr(
          pathPtr.cast(),
          namePtr.cast(),
          buf.cast(),
          value.length,
          0,
          0,
        ) ==
        0) {
      return null;
    }
    return posixFailure(
      'setxattr(${DarwinBackupExclusion._exclusionAttribute}) failed',
      path,
      xnuNumbers.errno(),
    );
  } finally {
    calloc
      ..free(pathPtr)
      ..free(namePtr)
      ..free(buf);
  }
}

FileSystemException? _removeAttributeFailureNative(String path, String name) {
  final pathPtr = path.toNativeUtf8();
  final namePtr = name.toNativeUtf8();
  try {
    if (removeXattr(pathPtr.cast(), namePtr.cast(), 0) == 0) return null;
    final code = xnuNumbers.errno();
    if (code == xnuEnoattr) return null;
    return posixFailure('removexattr($name) failed', path, code);
  } finally {
    calloc
      ..free(pathPtr)
      ..free(namePtr);
  }
}

Uint8List? _readRawAttributeNative(String path, String name) {
  final pathPtr = path.toNativeUtf8();
  final namePtr = name.toNativeUtf8();
  try {
    final size = getXattr(pathPtr.cast(), namePtr.cast(), nullptr, 0, 0, 0);
    if (size < 0) return null;
    final buf = calloc<Uint8>(size == 0 ? 1 : size);
    try {
      final got = getXattr(
        pathPtr.cast(),
        namePtr.cast(),
        buf.cast(),
        size,
        0,
        0,
      );
      return got < 0 ? null : Uint8List.fromList(buf.asTypedList(got));
    } finally {
      calloc.free(buf);
    }
  } finally {
    calloc
      ..free(pathPtr)
      ..free(namePtr);
  }
}

bool _writeRawAttributeNative(String path, String name, List<int> bytes) {
  final pathPtr = path.toNativeUtf8();
  final namePtr = name.toNativeUtf8();
  final buf = calloc<Uint8>(bytes.isEmpty ? 1 : bytes.length);
  try {
    buf.asTypedList(bytes.length).setAll(0, bytes);
    return setXattr(
          pathPtr.cast(),
          namePtr.cast(),
          buf.cast(),
          bytes.length,
          0,
          0,
        ) ==
        0;
  } finally {
    calloc
      ..free(pathPtr)
      ..free(namePtr)
      ..free(buf);
  }
}

bool _setExclusionNative(String path) {
  final pathPtr = path.toNativeUtf8();
  try {
    final url = cfUrlCreate(nullptr, pathPtr, pathPtr.length, 1);
    if (url == nullptr) return false;
    try {
      return cfUrlSetProperty(
            url,
            kIsExcludedFromBackupKey,
            kCFBooleanTrue,
            nullptr,
          ) !=
          0;
    } finally {
      cfRelease(url);
    }
  } finally {
    calloc.free(pathPtr);
  }
}

bool _isExcludedNative(String path) {
  final pathPtr = path.toNativeUtf8();
  final url = cfUrlCreate(nullptr, pathPtr, pathPtr.length, 1);
  calloc.free(pathPtr);
  if (url == nullptr) return false;
  final valueOut = calloc<Pointer<Void>>();
  try {
    final ok = cfUrlCopyProperty(
      url,
      kIsExcludedFromBackupKey,
      valueOut,
      nullptr,
    );
    final value = valueOut.value;
    if (ok == 0 || value == nullptr) return false;
    final excluded = cfBooleanGetValue(value) != 0;
    cfRelease(value);
    return excluded;
  } finally {
    calloc.free(valueOut);
    cfRelease(url);
  }
}
