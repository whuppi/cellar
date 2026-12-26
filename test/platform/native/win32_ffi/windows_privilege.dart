// vm-only: lets the access lists of a folder count for an administrator, through
// advapi32, for the Windows refusal tests. Test code only: nothing in lib uses
// it.
import 'dart:ffi';
import 'dart:io' show Process, ProcessException;

import 'package:ffi/ffi.dart';

/// `TOKEN_ADJUST_PRIVILEGES` and `TOKEN_QUERY` (`winnt.h`).
const int _tokenAdjustAndQuery = 0x0020 | 0x0008;

/// `SE_PRIVILEGE_ENABLED` (`winnt.h`).
const int _privilegeEnabled = 0x00000002;

/// The bytes of a `TOKEN_PRIVILEGES` with one entry: a count of 4 bytes, a
/// `LUID` of 8 and the attributes of 4, with no gap (`winnt.h` packs the entry
/// to 4).
const int _onePrivilege = 16;

/// The restore privilege of this process, switched off until [giveBack].
///
/// An administrator's elevated session may have `SeRestorePrivilege` enabled.
/// "This privilege causes the system to grant all write access control to any
/// file, regardless of the ACL specified for the file" (Microsoft, Privilege
/// Constants). A rename opens its target folder for `FILE_ADD_FILE` with backup
/// intent (MS-FSA 2.1.5.15.12), and such an open is granted by the privilege
/// (MS-FSA 2.1.5.1), so a folder that denies "add file" refuses nothing. With
/// the privilege off, the access list decides.
final class RestorePrivilegeOff {
  RestorePrivilegeOff._({required this.wasEnabled});

  /// Switches the privilege off for the whole process. A process that does not
  /// hold it, or holds it switched off, is left as it is.
  factory RestorePrivilegeOff.take() =>
      RestorePrivilegeOff._(wasEnabled: _set(enabled: false));

  /// Whether the privilege was enabled, so that the access lists of a folder did
  /// not count for a rename in this process.
  final bool wasEnabled;

  bool _givenBack = false;

  /// Switches the privilege on again when it was on. A second call does nothing.
  void giveBack() {
    if (_givenBack) return;
    _givenBack = true;
    if (wasEnabled) _set(enabled: true);
  }
}

/// Sets the privilege and answers whether it was enabled before.
bool _set({required bool enabled}) {
  final advapi32 = DynamicLibrary.open('advapi32.dll');
  final kernel32 = DynamicLibrary.open('kernel32.dll');
  final openProcessToken = advapi32
      .lookupFunction<
        Int32 Function(IntPtr, Uint32, Pointer<IntPtr>),
        int Function(int, int, Pointer<IntPtr>)
      >('OpenProcessToken');
  final lookupPrivilegeValue = advapi32
      .lookupFunction<
        Int32 Function(Pointer<Utf16>, Pointer<Utf16>, Pointer<Uint8>),
        int Function(Pointer<Utf16>, Pointer<Utf16>, Pointer<Uint8>)
      >('LookupPrivilegeValueW');
  final adjustTokenPrivileges = advapi32
      .lookupFunction<
        Int32 Function(
          IntPtr,
          Int32,
          Pointer<Uint8>,
          Uint32,
          Pointer<Uint8>,
          Pointer<Uint32>,
        ),
        int Function(
          int,
          int,
          Pointer<Uint8>,
          int,
          Pointer<Uint8>,
          Pointer<Uint32>,
        )
      >('AdjustTokenPrivileges');
  final closeHandle = kernel32
      .lookupFunction<Int32 Function(IntPtr), int Function(int)>('CloseHandle');
  final currentProcess = kernel32
      .lookupFunction<IntPtr Function(), int Function()>('GetCurrentProcess');

  final token = calloc<IntPtr>();
  final name = 'SeRestorePrivilege'.toNativeUtf16();
  final wanted = calloc<Uint8>(_onePrivilege);
  final before = calloc<Uint8>(_onePrivilege);
  final length = calloc<Uint32>();
  try {
    if (openProcessToken(currentProcess(), _tokenAdjustAndQuery, token) == 0) {
      throw StateError('OpenProcessToken refused this process its own token');
    }
    wanted.cast<Uint32>().value = 1;
    if (lookupPrivilegeValue(nullptr, name, wanted + 4) == 0) {
      throw StateError('LookupPrivilegeValueW knows no SeRestorePrivilege');
    }
    (wanted + 12).cast<Uint32>().value = enabled ? _privilegeEnabled : 0;
    final adjusted = adjustTokenPrivileges(
      token.value,
      0,
      wanted,
      _onePrivilege,
      before,
      length,
    );
    if (adjusted == 0) {
      throw StateError('AdjustTokenPrivileges refused the change');
    }
    // What was changed, as it was: nothing for a privilege that is not held or
    // that had the wanted state already.
    return before.cast<Uint32>().value == 1 &&
        (before + 12).cast<Uint32>().value & _privilegeEnabled != 0;
  } finally {
    if (token.value != 0) closeHandle(token.value);
    calloc
      ..free(token)
      ..free(name)
      ..free(wanted)
      ..free(before)
      ..free(length);
  }
}

/// A folder that lets files be deleted and takes no new name, until [open].
final class ClosedFolder {
  ClosedFolder._(this._path, this._privilege);

  /// Everyone, by its fixed identifier: the name differs by language.
  static const String _everyone = '*S-1-1-0';

  final String _path;
  final RestorePrivilegeOff _privilege;

  /// Whether the restore privilege was on, see [RestorePrivilegeOff].
  bool get privilegeWasEnabled => _privilege.wasEnabled;

  /// Denies everyone the right to add a file to the folder at [path]
  /// (`FILE_ADD_FILE`, which is `WD` for icacls), and switches the restore
  /// privilege of this process off, so that the denial counts.
  static Future<ClosedFolder> close(String path) async {
    final privilege = RestorePrivilegeOff.take();
    try {
      await _icacls(path, ['/deny', '$_everyone:(WD)']);
    } on Object catch (error, stack) {
      privilege.giveBack();
      Error.throwWithStackTrace(error, stack);
    }
    return ClosedFolder._(path, privilege);
  }

  /// Lets the folder take names again and gives the privilege back.
  Future<void> open() async {
    try {
      await _icacls(_path, ['/remove:d', _everyone]);
    } finally {
      _privilege.giveBack();
    }
  }

  static Future<void> _icacls(String path, List<String> change) async {
    final done = await Process.run('icacls', [path, ...change]);
    if (done.exitCode == 0) return;
    throw ProcessException(
      'icacls',
      [path, ...change],
      '${done.stdout}${done.stderr}',
      done.exitCode,
    );
  }
}
