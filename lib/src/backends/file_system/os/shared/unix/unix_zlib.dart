/// `crc32` of the zlib that a system ships.
library;

import 'dart:ffi';
import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/src/foundation/crc32.dart';
import 'package:ffi/ffi.dart';
import 'package:meta/meta.dart';

/// The bytes one call is handed. A leaf call keeps every isolate of the group
/// from a garbage collection until it returns, so it is short.
const int _sumBlock = 64 * 1024;

/// The input of the check value that the standard gives for this CRC-32.
final Uint8List _checkInput = Uint8List.fromList('123456789'.codeUnits);

/// zlib's `crc32`: the checksum before, the bytes, how many they are.
typedef ZlibCrc32 = int Function(int crc, Pointer<Uint8> bytes, int length);

/// `crc32` of the zlib at [library]; null when the library does not open, has
/// no such name, or does not give the check value of the standard.
SystemCrc32? zlibCrc32(String library) {
  final DynamicLibrary zlib;
  try {
    zlib = DynamicLibrary.open(library);
  } on ArgumentError {
    return null;
  }
  if (!zlib.providesSymbol('crc32')) return null;
  return checkedCrc32(
    zlib.lookupFunction<
      UnsignedLong Function(UnsignedLong, Pointer<Uint8>, UnsignedInt),
      ZlibCrc32
    >('crc32', isLeaf: true),
  );
}

/// Sums by [crc32], or null when it does not give the check value.
///
/// The bytes go through one block of native memory. It is allocated and freed
/// here, with no await between, so no error and no dispose can leave it behind.
@visibleForTesting
SystemCrc32? checkedCrc32(ZlibCrc32 crc32) {
  int sum(int crc, Uint8List bytes) {
    if (bytes.isEmpty) return crc;
    final length = min(_sumBlock, bytes.length);
    final block = malloc<Uint8>(length);
    try {
      final view = block.asTypedList(length);
      var summed = crc;
      for (var at = 0; at < bytes.length; at += length) {
        final count = min(length, bytes.length - at);
        view.setRange(0, count, bytes, at);
        summed = crc32(summed, block, count) & 0xFFFFFFFF;
      }
      return summed;
    } finally {
      malloc.free(block);
    }
  }

  return sum(0, _checkInput) == 0xCBF43926 ? sum : null;
}
