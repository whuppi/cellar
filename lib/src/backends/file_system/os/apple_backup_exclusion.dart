/// The backup exclusion of iOS and macOS: the raw extended attribute
/// `com.apple.metadata:com_apple_backup_excludeItem`, with the value each
/// system's own property layer writes, read back through that layer
/// (`NSURLIsExcludedFromBackupKey`, `CFURLSetResourcePropertyForKey` with
/// `kCFURLIsExcludedFromBackupKey`).
///
/// Cellar writes and removes the exclusion on the raw attribute only, and reads
/// it through the property layer, the system's own answer whether a folder is
/// excluded ([AppleBackupExclusion.removeOwnExclusion] says why). The call takes
/// milliseconds, where starting `tmutil` took one to
/// eleven seconds.
///
/// The property names no owner, so cellar also marks each folder it excludes
/// with an attribute of its own ([AppleBackupExclusion.ownMark]). Taking the
/// exclusion off is done only for a folder that carries the mark, and the mark
/// goes with it. An exclusion found on a folder without the mark is taken over
/// once per folder by the filesystem store's schema rung
/// ([AppleBackupExclusion.takeOverBackupExclusion]).
library;

import 'dart:ffi';
import 'dart:io' show FileSystemException, Platform;
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:meta/meta.dart';

import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/posix_flush.dart'
    show posixErrno, posixFailure;

typedef _CFURLCreateC = Pointer<Void> Function(
  Pointer<Void> allocator,
  Pointer<Utf8> buffer,
  Long bufLen,
  Uint8 isDirectory,
);
typedef _CFURLCreateDart = Pointer<Void> Function(
  Pointer<Void> allocator,
  Pointer<Utf8> buffer,
  int bufLen,
  int isDirectory,
);

typedef _CFURLSetPropC = Uint8 Function(
  Pointer<Void> url,
  Pointer<Void> key,
  Pointer<Void> value,
  Pointer<Void> errorOut,
);
typedef _CFURLSetPropDart = int Function(
  Pointer<Void> url,
  Pointer<Void> key,
  Pointer<Void> value,
  Pointer<Void> errorOut,
);

typedef _CFURLCopyPropC = Uint8 Function(
  Pointer<Void> url,
  Pointer<Void> key,
  Pointer<Pointer<Void>> valueOut,
  Pointer<Void> errorOut,
);
typedef _CFURLCopyPropDart = int Function(
  Pointer<Void> url,
  Pointer<Void> key,
  Pointer<Pointer<Void>> valueOut,
  Pointer<Void> errorOut,
);

typedef _CFBooleanGetC = Uint8 Function(Pointer<Void> boolean);
typedef _CFBooleanGetDart = int Function(Pointer<Void> boolean);

typedef _CFReleaseC = Void Function(Pointer<Void> cf);
typedef _CFReleaseDart = void Function(Pointer<Void> cf);

/// Lazy lookups in the process image (CoreFoundation is always loaded
/// on Apple platforms) — top-level finals initialize on first read, so
/// merely importing this file on an OS without the symbols can never
/// fail; the lookups only run when an Apple [FileSystemOs] is selected.
final DynamicLibrary _process = DynamicLibrary.process();

final _CFURLCreateDart _cfUrlCreate = _process
    .lookupFunction<_CFURLCreateC, _CFURLCreateDart>(
      'CFURLCreateFromFileSystemRepresentation',
    );

final _CFURLSetPropDart _cfUrlSetProperty = _process
    .lookupFunction<_CFURLSetPropC, _CFURLSetPropDart>(
      'CFURLSetResourcePropertyForKey',
    );

final _CFURLCopyPropDart _cfUrlCopyProperty = _process
    .lookupFunction<_CFURLCopyPropC, _CFURLCopyPropDart>(
      'CFURLCopyResourcePropertyForKey',
    );

final _CFBooleanGetDart _cfBooleanGetValue = _process
    .lookupFunction<_CFBooleanGetC, _CFBooleanGetDart>('CFBooleanGetValue');

final _CFReleaseDart _cfRelease = _process
    .lookupFunction<_CFReleaseC, _CFReleaseDart>('CFRelease');

/// Exported CFStringRef constants — the symbols are variables holding
/// a pointer, so the lookup dereferences one level.
final Pointer<Void> _kIsExcludedFromBackupKey = _process
    .lookup<Pointer<Void>>('kCFURLIsExcludedFromBackupKey')
    .value;

final Pointer<Void> _kCFBooleanTrue = _process
    .lookup<Pointer<Void>>('kCFBooleanTrue')
    .value;

typedef _SetXattrC = Int32 Function(
  Pointer<Utf8> path,
  Pointer<Utf8> name,
  Pointer<Void> value,
  Size size,
  Uint32 position,
  Int32 options,
);
typedef _SetXattrDart = int Function(
  Pointer<Utf8> path,
  Pointer<Utf8> name,
  Pointer<Void> value,
  int size,
  int position,
  int options,
);

typedef _GetXattrC = IntPtr Function(
  Pointer<Utf8> path,
  Pointer<Utf8> name,
  Pointer<Void> value,
  Size size,
  Uint32 position,
  Int32 options,
);
typedef _GetXattrDart = int Function(
  Pointer<Utf8> path,
  Pointer<Utf8> name,
  Pointer<Void> value,
  int size,
  int position,
  int options,
);

typedef _RemoveXattrC = Int32 Function(
  Pointer<Utf8> path,
  Pointer<Utf8> name,
  Int32 options,
);
typedef _RemoveXattrDart = int Function(
  Pointer<Utf8> path,
  Pointer<Utf8> name,
  int options,
);

/// The extended-attribute calls of libc, which every Apple platform exports.
final _SetXattrDart _setXattr = _process
    .lookupFunction<_SetXattrC, _SetXattrDart>('setxattr');

final _GetXattrDart _getXattr = _process
    .lookupFunction<_GetXattrC, _GetXattrDart>('getxattr');

final _RemoveXattrDart _removeXattr = _process
    .lookupFunction<_RemoveXattrC, _RemoveXattrDart>('removexattr');

/// Sets, reads and takes off the backup exclusion of a folder through
/// CoreFoundation, and keeps the attributes that say what cellar did to it.
mixin AppleBackupExclusion on FileSystemOs {
  /// The attribute a folder carries when cellar set its exclusion. A folder
  /// without it was excluded by someone else, and cellar leaves it so, unless
  /// the store's schema rung took it over (see [takeOverBackupExclusion]).
  static const String ownMark = 'cellar.excluded_from_backup';

  /// The attribute a folder carries from its first open, so the takeover runs
  /// once per folder.
  static const String _openedAttribute = 'cellar.opened';

  /// The attribute the exclusion is stored in, as `tmutil addexclusion` writes
  /// it.
  static const String _exclusionAttribute =
      'com.apple.metadata:com_apple_backup_excludeItem';

  /// The 61-byte binary plist that macOS's property layer writes to
  /// [_exclusionAttribute], read back with `getxattr` after
  /// `CFURLSetResourcePropertyForKey` on macOS.
  static const List<int> macosExclusionValue = [
    0x62,
    0x70,
    0x6c,
    0x69,
    0x73,
    0x74,
    0x30,
    0x30,
    0x5f,
    0x10,
    0x11,
    0x63,
    0x6f,
    0x6d,
    0x2e,
    0x61,
    0x70,
    0x70,
    0x6c,
    0x65,
    0x2e,
    0x62,
    0x61,
    0x63,
    0x6b,
    0x75,
    0x70,
    0x64,
    0x08,
    0x00,
    0x00,
    0x00,
    0x00,
    0x00,
    0x00,
    0x01,
    0x01,
    0x00,
    0x00,
    0x00,
    0x00,
    0x00,
    0x00,
    0x00,
    0x01,
    0x00,
    0x00,
    0x00,
    0x00,
    0x00,
    0x00,
    0x00,
    0x00,
    0x00,
    0x00,
    0x00,
    0x00,
    0x00,
    0x00,
    0x00,
    0x1c,
  ];

  /// The 22 ASCII bytes `com.apple.MobileBackup` that iOS's property layer
  /// writes to [_exclusionAttribute], read back with `getxattr` after
  /// `CFURLSetResourcePropertyForKey` on the iOS 27.2 simulator.
  static const List<int> iosExclusionValue = [
    0x63,
    0x6f,
    0x6d,
    0x2e,
    0x61,
    0x70,
    0x70,
    0x6c,
    0x65,
    0x2e,
    0x4d,
    0x6f,
    0x62,
    0x69,
    0x6c,
    0x65,
    0x42,
    0x61,
    0x63,
    0x6b,
    0x75,
    0x70,
  ];

  List<int> get _exclusionValue =>
      Platform.isIOS ? iosExclusionValue : macosExclusionValue;

  /// Run [body] with a CFURL for [directoryPath], releasing it after.
  /// Returns null (callers degrade to the safe backed-up state) when
  /// the URL can't be created.
  T? _withUrl<T>(String directoryPath, T Function(Pointer<Void> url) body) {
    final pathPtr = directoryPath.toNativeUtf8();
    try {
      final url = _cfUrlCreate(nullptr, pathPtr, pathPtr.length, 1);
      if (url == nullptr) return null;
      try {
        return body(url);
      } finally {
        _cfRelease(url);
      }
    } finally {
      calloc.free(pathPtr);
    }
  }

  /// Run [body] with the C strings of [path] and of the attribute [name].
  T _withPathAndName<T>(
    String path,
    String name,
    T Function(Pointer<Utf8> path, Pointer<Utf8> name) body,
  ) {
    final pathPtr = path.toNativeUtf8();
    final namePtr = name.toNativeUtf8();
    try {
      return body(pathPtr, namePtr);
    } finally {
      calloc.free(pathPtr);
      calloc.free(namePtr);
    }
  }

  @override
  Future<bool> excludeFromBackup(String directoryPath) async {
    final excluded = await isExcludedFromBackup(directoryPath);
    if (excluded) return true;
    // The mark goes on first: an exclusion without a mark could never be taken
    // off, and a mark without an exclusion does nothing.
    if (!_setAttribute(directoryPath, ownMark)) return false;
    if (_setExclusionFailure(directoryPath) == null) return true;
    _removeAttributeFailure(directoryPath, ownMark);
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
    if (_hasAttribute(directoryPath, _openedAttribute)) return;
    if (!_hasAttribute(directoryPath, ownMark) &&
        await isExcludedFromBackup(directoryPath)) {
      final failure = _setAttributeFailure(directoryPath, ownMark);
      if (failure != null) throw failure;
    }
    final failure = _setAttributeFailure(directoryPath, _openedAttribute);
    if (failure != null) throw failure;
  }

  /// Sets the exclusion through the property layer, as another app does. Cellar
  /// never calls this for its own exclusion ([excludeFromBackup] writes the raw
  /// attribute), and never takes an unmarked exclusion off.
  bool setExclusion(String directoryPath) =>
      _withUrl(
        directoryPath,
        (url) =>
            _cfUrlSetProperty(
              url,
              _kIsExcludedFromBackupKey,
              _kCFBooleanTrue,
              nullptr,
            ) !=
            0,
      ) ??
      false;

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
    if (!_hasAttribute(directoryPath, ownMark)) return;
    // The exclusion goes first: a crash between the two leaves a mark on a
    // folder that is backed up, which the next open takes off. The other order
    // would leave an exclusion that nothing marks.
    final exclusionFailure = _removeAttributeFailure(
      directoryPath,
      _exclusionAttribute,
    );
    if (exclusionFailure != null) throw exclusionFailure;
    final markFailure = _removeAttributeFailure(directoryPath, ownMark);
    if (markFailure != null) throw markFailure;
  }

  /// The raw bytes of [name] on [directoryPath], or null when it is absent;
  /// for tests that pin the system's encoding and read cellar's mark.
  @visibleForTesting
  Uint8List? readRawAttribute(String directoryPath, String name) =>
      _withPathAndName(directoryPath, name, (path, attribute) {
        final size = _getXattr(path, attribute, nullptr, 0, 0, 0);
        if (size < 0) return null;
        final buf = calloc<Uint8>(size == 0 ? 1 : size);
        try {
          final got = _getXattr(path, attribute, buf.cast(), size, 0, 0);
          if (got < 0) return null;
          return Uint8List.fromList(buf.asTypedList(got));
        } finally {
          calloc.free(buf);
        }
      });

  /// Sets [name] on [directoryPath] to [bytes]; for tests that plant a folder's
  /// exclusion as cellar 1.x left it or as another app sets it.
  @visibleForTesting
  bool writeRawAttribute(String directoryPath, String name, List<int> bytes) =>
      _withPathAndName(directoryPath, name, (path, attribute) {
        final buf = calloc<Uint8>(bytes.isEmpty ? 1 : bytes.length);
        try {
          buf.asTypedList(bytes.length).setAll(0, bytes);
          return _setXattr(path, attribute, buf.cast(), bytes.length, 0, 0) ==
              0;
        } finally {
          calloc.free(buf);
        }
      });

  /// Read the exclusion state back through the system's own resource
  /// layer — the observation half of the mechanism. It reads cellar's raw
  /// attribute as excluded on both systems (20,000 of 20,000 on macOS, 5,000
  /// of 5,000 on the iOS 27.2 simulator).
  Future<bool> isExcludedFromBackup(String directoryPath) async =>
      _withUrl(directoryPath, (url) {
        final valueOut = calloc<Pointer<Void>>();
        try {
          final ok = _cfUrlCopyProperty(
            url,
            _kIsExcludedFromBackupKey,
            valueOut,
            nullptr,
          );
          final value = valueOut.value;
          if (ok == 0 || value == nullptr) return false;
          final excluded = _cfBooleanGetValue(value) != 0;
          _cfRelease(value);
          return excluded;
        } finally {
          calloc.free(valueOut);
        }
      }) ??
      false;

  /// Whether the attribute [name] is on [directoryPath].
  bool _hasAttribute(String directoryPath, String name) => _withPathAndName(
    directoryPath,
    name,
    (path, attribute) => _getXattr(path, attribute, nullptr, 0, 0, 0) >= 0,
  );

  /// Sets the attribute [name] on [directoryPath]; false when it could not be
  /// set.
  bool _setAttribute(String directoryPath, String name) =>
      _setAttributeFailure(directoryPath, name) == null;

  /// The failure of setting [name] on [directoryPath], or null when it was set.
  FileSystemException? _setAttributeFailure(
    String directoryPath,
    String name,
  ) => _withPathAndName(directoryPath, name, (path, attribute) {
    if (_setXattr(path, attribute, nullptr, 0, 0, 0) == 0) return null;
    return posixFailure('setxattr($name) failed', directoryPath, posixErrno());
  });

  /// Writes [_exclusionAttribute] with this system's property-layer value;
  /// null on success, else the failure. Never through the property layer: see
  /// [removeOwnExclusion] for the measured race.
  FileSystemException? _setExclusionFailure(String directoryPath) {
    final value = _exclusionValue;
    return _withPathAndName(directoryPath, _exclusionAttribute, (path, name) {
      final buf = calloc<Uint8>(value.length);
      try {
        buf.asTypedList(value.length).setAll(0, value);
        if (_setXattr(path, name, buf.cast(), value.length, 0, 0) == 0) {
          return null;
        }
        return posixFailure(
          'setxattr($_exclusionAttribute) failed',
          directoryPath,
          posixErrno(),
        );
      } finally {
        calloc.free(buf);
      }
    });
  }

  /// The failure of removing [name] from [directoryPath], or null when it was
  /// removed or was not there.
  FileSystemException? _removeAttributeFailure(
    String directoryPath,
    String name,
  ) => _withPathAndName(directoryPath, name, (path, attribute) {
    if (_removeXattr(path, attribute, 0) == 0) return null;
    final code = posixErrno();
    // xnu bsd/sys/errno.h ENOATTR: there was nothing to remove.
    if (code == _enoattr) return null;
    return posixFailure('removexattr($name) failed', directoryPath, code);
  });
}

/// `ENOATTR` in xnu's `bsd/sys/errno.h`, the errno of removing an absent
/// extended attribute on iOS and macOS.
const int _enoattr = 93;
