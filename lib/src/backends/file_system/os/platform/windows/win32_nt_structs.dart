/// The NT structs the Windows calls take, laid out as the C structs of a 64-bit
/// target (plan section 1.2). Each field's offset is checked by
/// test/platform/native/win32_ffi/win32_structs_battery.dart.
library;

import 'dart:ffi';

import 'package:ffi/ffi.dart' show Utf16;

/// `UNICODE_STRING` (phnt `ntdef.h`; Microsoft's UNICODE_STRING page). Plan
/// 1.2: 16 bytes on a 64-bit target, the fields at 0, 2 and 8. The length is
/// in bytes and holds no closing zero.
final class UnicodeString extends Struct {
  /// The length of the text in bytes, at offset 0.
  @Uint16()
  external int length;

  /// The size of [buffer] in bytes, at offset 2.
  @Uint16()
  external int maximumLength;

  /// The text, at offset 8.
  external Pointer<Utf16> buffer;
}

/// `OBJECT_ATTRIBUTES` (phnt `ntdef.h`; Microsoft's OBJECT_ATTRIBUTES page).
/// Plan 1.2: 48 bytes on a 64-bit target, the fields at 0, 8, 16, 24, 32 and
/// 40.
final class ObjectAttributes extends Struct {
  /// The size of this struct in bytes, 48, at offset 0.
  @Uint32()
  external int length;

  /// The root folder's handle, 0 for a full path, at offset 8.
  @IntPtr()
  external int rootDirectory;

  /// The name, at offset 16.
  external Pointer<UnicodeString> objectName;

  /// The flags, such as case insensitivity, at offset 24.
  @Uint32()
  external int attributes;

  /// The security descriptor, null here, at offset 32.
  external Pointer<Void> securityDescriptor;

  /// The quality of service, null here, at offset 40.
  external Pointer<Void> securityQualityOfService;
}

/// `IO_STATUS_BLOCK` (phnt `ntioapi.h`). Plan 1.2: 16 bytes on a 64-bit
/// target, the fields at 0 and 8. The status is a union with a pointer, so the
/// status a call answers is its return value, never this field.
final class IoStatusBlock extends Struct {
  /// The status, a union with a pointer; the call's return value is the
  /// status, so this field is never read. Offset 0.
  @IntPtr()
  external int status;

  /// The bytes a call transferred, at offset 8.
  @UintPtr()
  external int information;
}

/// `FILE_STANDARD_INFORMATION` (phnt `ntioapi.h`; Microsoft's page of the
/// same name). Plan 1.2: 24 bytes, the fields at 0, 8, 16, 20 and 21.
final class FileStandardInformation extends Struct {
  /// The bytes the file takes on disk, at offset 0.
  @Int64()
  external int allocationSize;

  /// The file's size in bytes, at offset 8.
  @Int64()
  external int endOfFile;

  /// The number of hard links, at offset 16.
  @Uint32()
  external int numberOfLinks;

  /// Non-zero when the file is in the middle of being deleted, at offset 20.
  @Uint8()
  external int deletePending;

  /// Non-zero when the path is a folder, at offset 21.
  @Uint8()
  external int directory;
}
