import 'dart:ffi';
import 'dart:io' show FileSystemException, OSError;

import 'package:ffi/ffi.dart';

/// Lookups run once, on the first use, so importing this file on a system
/// without a symbol never fails.
final DynamicLibrary _process = DynamicLibrary.process();

final Pointer<Utf8> Function(int code) _strerror = _process
    .lookupFunction<Pointer<Utf8> Function(Int), Pointer<Utf8> Function(int)>(
      'strerror',
    );

/// The message the C library gives for the error number [code].
String unixStrerror(int code) => _strerror(code).toDartString();

/// The failure [message] on [path] with the error number [code]. The number is
/// read by the caller right after the call, since `errno` is only meaningful
/// until the next call.
FileSystemException posixFailure(String message, String path, int code) =>
    FileSystemException(message, path, OSError(unixStrerror(code), code));
