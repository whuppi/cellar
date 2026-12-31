// vm-only: the file-system ports, which use dart:io and dart:ffi.
import 'dart:io';

import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/android/android_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/ios/ios_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/linux/linux_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/macos/macos_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/windows/win32_ffi_calls.dart';
import 'package:cellar/src/backends/file_system/os/platform/windows/windows_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/shared/dart_io/call_limit.dart';

/// The port a store on this system has, with its long calls under [limit].
FileSystemOs hostPortWith(CallLimit limit) =>
    switch (Platform.operatingSystem) {
      'windows' => WindowsFileSystemOs(
        calls: Win32FfiCalls(),
        longCalls: limit,
      ),
      'macos' => MacosFileSystemOs(longCalls: limit),
      'ios' => IosFileSystemOs(longCalls: limit),
      'android' => AndroidFileSystemOs(longCalls: limit),
      _ => LinuxFileSystemOs(longCalls: limit),
    };
