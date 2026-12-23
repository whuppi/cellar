/// The extended-attribute calls of libc through `dart:ffi`, which every Apple
/// platform exports: `setxattr`, `getxattr` and `removexattr`. Lookups run once,
/// on first use.
library;

import 'dart:ffi';

import 'package:ffi/ffi.dart';

final DynamicLibrary _process = DynamicLibrary.process();

/// `setxattr`, as C declares it.
typedef SetXattrC = Int32 Function(
  Pointer<Utf8> path,
  Pointer<Utf8> name,
  Pointer<Void> value,
  Size size,
  Uint32 position,
  Int32 options,
);

/// `setxattr`, as Dart calls it.
typedef SetXattrDart = int Function(
  Pointer<Utf8> path,
  Pointer<Utf8> name,
  Pointer<Void> value,
  int size,
  int position,
  int options,
);

/// `getxattr`, as C declares it.
typedef GetXattrC = IntPtr Function(
  Pointer<Utf8> path,
  Pointer<Utf8> name,
  Pointer<Void> value,
  Size size,
  Uint32 position,
  Int32 options,
);

/// `getxattr`, as Dart calls it.
typedef GetXattrDart = int Function(
  Pointer<Utf8> path,
  Pointer<Utf8> name,
  Pointer<Void> value,
  int size,
  int position,
  int options,
);

/// `removexattr`, as C declares it.
typedef RemoveXattrC = Int32 Function(
  Pointer<Utf8> path,
  Pointer<Utf8> name,
  Int32 options,
);

/// `removexattr`, as Dart calls it.
typedef RemoveXattrDart = int Function(
  Pointer<Utf8> path,
  Pointer<Utf8> name,
  int options,
);

/// Sets an extended attribute: `setxattr`.
final SetXattrDart setXattr = _process.lookupFunction<SetXattrC, SetXattrDart>(
  'setxattr',
);

/// Reads an extended attribute: `getxattr`.
final GetXattrDart getXattr = _process.lookupFunction<GetXattrC, GetXattrDart>(
  'getxattr',
);

/// Removes an extended attribute: `removexattr`.
final RemoveXattrDart removeXattr = _process
    .lookupFunction<RemoveXattrC, RemoveXattrDart>('removexattr');
