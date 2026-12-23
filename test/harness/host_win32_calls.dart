// vm-only: the Windows calls of this host: the real ones on Windows, the dart:io imitation elsewhere.
import 'dart:io' show Platform;

import 'package:cellar/src/backends/file_system/os/platform/windows/win32_calls.dart';
import 'package:cellar/src/backends/file_system/os/platform/windows/win32_ffi_calls.dart';

import 'dart_io_win32_calls.dart';

/// The Windows calls a test builds a Windows port with: the real ones on
/// Windows, where the port runs, and the `dart:io` imitation elsewhere, which
/// is what the port did on every host before its calls were passed in.
Win32Calls hostWin32Calls() =>
    Platform.isWindows ? Win32FfiCalls() : const DartIoWin32Calls();
