// vm-only: the NT structs of win32_nt_structs.dart, checked by their C layout.
import 'dart:ffi';
import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/os/platform/windows/win32_nt_structs.dart';
import 'package:ffi/ffi.dart' show Utf16, calloc;
import 'package:test/test.dart';

/// The [size] bytes at [pointer] as little-endian data, for offset checks.
ByteData _rawBytes(Pointer<Void> pointer, int size) =>
    ByteData.sublistView(pointer.cast<Uint8>().asTypedList(size));

/// The 64-bit word at [offset] of [data], read as two 32-bit halves: dart2js
/// has no 64-bit accessor, and the suite also runs there.
int _word(ByteData data, int offset, Endian endian) {
  final low = data.getUint32(offset, endian);
  final high = data.getUint32(offset + 4, endian);
  return high * 0x100000000 + low;
}

/// The layouts of plan section 1.2, on a 64-bit target. A host that is not
/// 64-bit has other sizes, so the group is skipped there by asking the size of
/// a pointer, not by naming a platform.
void registerWin32StructTests() {
  final is64Bit = sizeOf<IntPtr>() == 8;
  group('the NT structs', () {
    test('UnicodeString is 16 bytes, its fields at 0, 2 and 8', () {
      final text = calloc<UnicodeString>();
      addTearDown(() => calloc.free(text));
      expect(sizeOf<UnicodeString>(), 16);
      final units = calloc<Uint16>();
      addTearDown(() => calloc.free(units));
      final buffer = units.cast<Utf16>();
      text.ref
        ..length = 0x1122
        ..maximumLength = 0x3344
        ..buffer = buffer;
      final raw = _rawBytes(text.cast(), sizeOf<UnicodeString>());
      expect(raw.getUint16(0, Endian.little), 0x1122);
      expect(raw.getUint16(2, Endian.little), 0x3344);
      expect(_word(raw, 8, Endian.little), buffer.address);
    }, skip: is64Bit ? false : 'needs a 64-bit host');

    test(
      'ObjectAttributes is 48 bytes, its fields at 0, 8, 16, 24, 32 and 40',
      () {
        final attributes = calloc<ObjectAttributes>();
        addTearDown(() => calloc.free(attributes));
        expect(sizeOf<ObjectAttributes>(), 48);
        final name = calloc<UnicodeString>();
        addTearDown(() => calloc.free(name));
        attributes.ref
          ..length = 48
          ..rootDirectory = 0x0102030405060708
          ..objectName = name
          ..attributes = 0x55667788
          ..securityDescriptor = nullptr
          ..securityQualityOfService = nullptr;
        final raw = _rawBytes(attributes.cast(), sizeOf<ObjectAttributes>());
        expect(raw.getUint32(0, Endian.little), 48);
        expect(_word(raw, 8, Endian.little), 0x0102030405060708);
        expect(_word(raw, 16, Endian.little), name.address);
        expect(raw.getUint32(24, Endian.little), 0x55667788);
        expect(_word(raw, 32, Endian.little), 0);
        expect(_word(raw, 40, Endian.little), 0);
      },
      skip: is64Bit ? false : 'needs a 64-bit host',
    );

    test('IoStatusBlock is 16 bytes, the information at 8', () {
      final block = calloc<IoStatusBlock>();
      addTearDown(() => calloc.free(block));
      expect(sizeOf<IoStatusBlock>(), 16);
      block.ref.information = 0x0a0b0c0d;
      final raw = _rawBytes(block.cast(), sizeOf<IoStatusBlock>());
      expect(_word(raw, 8, Endian.little), 0x0a0b0c0d);
    }, skip: is64Bit ? false : 'needs a 64-bit host');

    test('FileStandardInformation is 24 bytes, its fields at 0, 8, 16, 20 and '
        '21', () {
      final info = calloc<FileStandardInformation>();
      addTearDown(() => calloc.free(info));
      expect(sizeOf<FileStandardInformation>(), 24);
      info.ref
        ..allocationSize = 0x0102030405060708
        ..endOfFile = 0x1112131415161718
        ..numberOfLinks = 0x21222324
        ..deletePending = 1
        ..directory = 0;
      final raw = _rawBytes(info.cast(), sizeOf<FileStandardInformation>());
      expect(_word(raw, 0, Endian.little), 0x0102030405060708);
      expect(_word(raw, 8, Endian.little), 0x1112131415161718);
      expect(raw.getUint32(16, Endian.little), 0x21222324);
      expect(raw.getUint8(20), 1);
      expect(raw.getUint8(21), 0);
    }, skip: is64Bit ? false : 'needs a 64-bit host');
  });
}
