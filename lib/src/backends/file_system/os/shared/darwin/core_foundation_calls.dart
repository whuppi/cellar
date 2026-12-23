/// The CoreFoundation calls of the backup exclusion, through `dart:ffi`: the
/// URL of a folder, its exclusion property, and the release of what
/// CoreFoundation returns. Lookups run once, on first use.
library;

import 'dart:ffi';

import 'package:ffi/ffi.dart';

/// Lazy lookups in the process image (CoreFoundation is always loaded
/// on Apple platforms) — top-level finals initialize on first read, so
/// merely importing this file on an OS without the symbols can never
/// fail; the lookups only run when an Apple `FileSystemOs` is selected.
typedef CFURLCreateC = Pointer<Void> Function(
  Pointer<Void> allocator,
  Pointer<Utf8> buffer,
  Long bufLen,
  Uint8 isDirectory,
);

/// `CFURLCreateFromFileSystemRepresentation`, as Dart calls it.
typedef CFURLCreateDart = Pointer<Void> Function(
  Pointer<Void> allocator,
  Pointer<Utf8> buffer,
  int bufLen,
  int isDirectory,
);

/// `CFURLSetResourcePropertyForKey`, as C declares it.
typedef CFURLSetPropC = Uint8 Function(
  Pointer<Void> url,
  Pointer<Void> key,
  Pointer<Void> value,
  Pointer<Void> errorOut,
);

/// `CFURLSetResourcePropertyForKey`, as Dart calls it.
typedef CFURLSetPropDart = int Function(
  Pointer<Void> url,
  Pointer<Void> key,
  Pointer<Void> value,
  Pointer<Void> errorOut,
);

/// `CFURLCopyResourcePropertyForKey`, as C declares it.
typedef CFURLCopyPropC = Uint8 Function(
  Pointer<Void> url,
  Pointer<Void> key,
  Pointer<Pointer<Void>> valueOut,
  Pointer<Void> errorOut,
);

/// `CFURLCopyResourcePropertyForKey`, as Dart calls it.
typedef CFURLCopyPropDart = int Function(
  Pointer<Void> url,
  Pointer<Void> key,
  Pointer<Pointer<Void>> valueOut,
  Pointer<Void> errorOut,
);

/// `CFBooleanGetValue`, as C declares it.
typedef CFBooleanGetC = Uint8 Function(Pointer<Void> boolean);

/// `CFBooleanGetValue`, as Dart calls it.
typedef CFBooleanGetDart = int Function(Pointer<Void> boolean);

/// `CFRelease`, as C declares it.
typedef CFReleaseC = Void Function(Pointer<Void> cf);

/// `CFRelease`, as Dart calls it.
typedef CFReleaseDart = void Function(Pointer<Void> cf);

final DynamicLibrary _process = DynamicLibrary.process();

/// The URL of a path: `CFURLCreateFromFileSystemRepresentation`.
final CFURLCreateDart cfUrlCreate = _process
    .lookupFunction<CFURLCreateC, CFURLCreateDart>(
      'CFURLCreateFromFileSystemRepresentation',
    );

/// Sets a resource property of a URL: `CFURLSetResourcePropertyForKey`.
final CFURLSetPropDart cfUrlSetProperty = _process
    .lookupFunction<CFURLSetPropC, CFURLSetPropDart>(
      'CFURLSetResourcePropertyForKey',
    );

/// Reads a resource property of a URL: `CFURLCopyResourcePropertyForKey`.
final CFURLCopyPropDart cfUrlCopyProperty = _process
    .lookupFunction<CFURLCopyPropC, CFURLCopyPropDart>(
      'CFURLCopyResourcePropertyForKey',
    );

/// The value of a CoreFoundation boolean: `CFBooleanGetValue`.
final CFBooleanGetDart cfBooleanGetValue = _process
    .lookupFunction<CFBooleanGetC, CFBooleanGetDart>('CFBooleanGetValue');

/// Releases a CoreFoundation object: `CFRelease`.
final CFReleaseDart cfRelease = _process
    .lookupFunction<CFReleaseC, CFReleaseDart>('CFRelease');

/// Exported CFStringRef constants — the symbols are variables holding
/// a pointer, so the lookup dereferences one level.
final Pointer<Void> kIsExcludedFromBackupKey = _process
    .lookup<Pointer<Void>>('kCFURLIsExcludedFromBackupKey')
    .value;

/// The CoreFoundation boolean true: `kCFBooleanTrue`.
final Pointer<Void> kCFBooleanTrue = _process
    .lookup<Pointer<Void>>('kCFBooleanTrue')
    .value;
