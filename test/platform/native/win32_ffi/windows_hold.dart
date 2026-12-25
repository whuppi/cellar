// vm-only: holds a file the way another program does, through kernel32, for
// the Windows refusal tests. Test code only: nothing in lib uses it.
import 'dart:async';
import 'dart:ffi';

import 'package:cellar/src/backends/file_system/os/platform/windows/win32_numbers.dart';
import 'package:ffi/ffi.dart';

/// The share mode of [holdSharingNothing]: no other open may read, write or
/// delete the file while the hold is open (`winnt.h`, value 0).
const int _shareNothing = 0;

/// `CreateFileW` of kernel32, with the arguments of the Win32 page.
typedef _CreateFileNative = IntPtr Function(
  Pointer<Utf16> name,
  Uint32 access,
  Uint32 share,
  Pointer<Void> security,
  Uint32 disposition,
  Uint32 attributes,
  IntPtr template,
);

/// Whether this host can hold a file the way [holdSharingNothing] does: the
/// kernel32 calls it needs are present. On a host without them the Windows
/// refusal tests are skipped.
bool windowsHoldsAvailable() {
  try {
    final kernel32 = DynamicLibrary.open('kernel32.dll');
    return kernel32.providesSymbol('CreateFileW') &&
        kernel32.providesSymbol('CloseHandle');
  } on Object {
    return false;
  }
}

/// A file held the way another program holds it. Until it is released no
/// other open of the file that asks to read, write or delete is let through.
/// [release] may be called more than once: only the first call closes the
/// handle.
final class Hold {
  Hold._(this._handle);

  int? _handle;

  /// Closes the handle, once.
  void release() {
    final handle = _handle;
    if (handle == null) return;
    _handle = null;
    final closeHandle = DynamicLibrary.open(
      'kernel32.dll',
    ).lookupFunction<Int32 Function(IntPtr), int Function(int)>('CloseHandle');
    closeHandle(handle);
  }

  /// Calls [release] once [after] has passed. The returned timer should be
  /// cancelled in a tear-down, so it never fires after the test.
  Timer releaseAfter(Duration after) => Timer(after, release);
}

/// Opens [path] for reading with no sharing and holds it. Throws a
/// [StateError] when Windows refuses the hold.
Hold holdSharingNothing(String path) => _holdWithShare(path, _shareNothing);

/// Opens [path] for reading with read and write sharing but without delete
/// sharing, as most native programs open a file. An open that asks to delete
/// the file is refused while the hold lasts. Throws a [StateError] when Windows
/// refuses the hold.
Hold holdWithoutDelete(String path) =>
    _holdWithShare(path, win32ShareRead | win32ShareWrite);

Hold _holdWithShare(String path, int share) {
  final createFile = DynamicLibrary.open('kernel32.dll')
      .lookupFunction<
        _CreateFileNative,
        int Function(Pointer<Utf16>, int, int, Pointer<Void>, int, int, int)
      >('CreateFileW');
  final name = path.toNativeUtf16();
  try {
    final handle = createFile(
      name,
      win32GenericRead,
      share,
      nullptr,
      win32OpenExisting,
      win32AttributeNormal,
      0,
    );
    if (handle == win32InvalidHandle) {
      throw StateError('CreateFileW refused the hold of $path');
    }
    return Hold._(handle);
  } finally {
    calloc.free(name);
  }
}
