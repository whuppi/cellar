/// The one runtime choice of the file-system port: which system's class answers
/// for this process, and the two test zones that override it.
library;

import 'dart:async';
import 'dart:io' show Platform;

import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/android/android_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/ios/ios_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/linux/linux_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/macos/macos_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/windows/win32_ffi_calls.dart';
import 'package:cellar/src/backends/file_system/os/platform/windows/windows_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/unsupported_system.dart';
import 'package:meta/meta.dart';

/// The system name or port a test models with [onOperatingSystem] or
/// [withFileSystemOs], or null to read the process's own.
final Object _operatingSystemKey = Object();

/// The file-system port for [system], the name `Platform.operatingSystem`
/// spells (for example `'linux'`), or the refusal of [unsupportedSystem]
/// when cellar does not claim it.
FileSystemOs _fileSystemOsFor(String system) {
  switch (system) {
    case 'windows':
      return WindowsFileSystemOs(calls: Win32FfiCalls());
    case 'macos':
      return MacosFileSystemOs();
    case 'ios':
      return IosFileSystemOs();
    case 'android':
      return AndroidFileSystemOs();
    case 'linux':
      return LinuxFileSystemOs();
    default:
      unsupportedSystem(system);
  }
}

/// The file-system port for the system this process runs on, or, inside
/// [onOperatingSystem] or [withFileSystemOs], the one a test models. A system
/// cellar does not claim gets [unsupportedSystem]'s refusal.
FileSystemOs currentFileSystemOs() {
  final chosen = Zone.current[_operatingSystemKey];
  if (chosen is FileSystemOs) return chosen;
  return _fileSystemOsFor(chosen as String? ?? Platform.operatingSystem);
}

/// Runs [body] as a process on [system], the name `Platform.operatingSystem`
/// spells (for example `'fuchsia'`): inside it [currentFileSystemOs] selects
/// for [system], and a system cellar does not claim gets
/// [unsupportedSystem]'s refusal. Only the VM tests call it: it models a
/// system this machine is not.
@visibleForTesting
T onOperatingSystem<T>(String system, T Function() body) =>
    runZoned(body, zoneValues: {_operatingSystemKey: system});

/// Runs [body] with [os] as [currentFileSystemOs]: a test models the port
/// itself, as `fileSystemBackendWithSeams` does for one backend. Only the VM
/// tests call it.
@visibleForTesting
T withFileSystemOs<T>(FileSystemOs os, T Function() body) =>
    runZoned(body, zoneValues: {_operatingSystemKey: os});
