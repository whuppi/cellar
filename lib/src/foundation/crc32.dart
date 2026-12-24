import 'dart:typed_data';

/// The cause of a corrupted-object error when the stored bytes have CRC-32
/// [actual] but the checksum kept with the object is [kept].
String crcMismatchCause(int actual, String kept) =>
    'the stored bytes have CRC-32 ${Crc32.text(actual)}, but the checksum '
    'kept with the object is $kept';

/// A running CRC-32 (the IEEE polynomial, as zip, gzip and PNG use it).
///
/// Feed the bytes in any number of pieces with [add]; [value] is the
/// checksum of everything added so far and can be read at any time.
final class Crc32 {
  /// A checksum of no bytes yet.
  Crc32();

  /// The checksum of [bytes] alone.
  static int of(List<int> bytes) => (Crc32()..add(bytes)).value;

  /// [value] as eight lower-case hex digits, the form a stored checksum has.
  static String text(int value) => value.toRadixString(16).padLeft(8, '0');

  static final Uint32List _table = _buildTable();

  static Uint32List _buildTable() {
    final table = Uint32List(256);
    for (var n = 0; n < 256; n++) {
      var c = n;
      for (var k = 0; k < 8; k++) {
        c = c & 1 == 1 ? 0xEDB88320 ^ (c >> 1) : c >> 1;
      }
      table[n] = c;
    }
    return table;
  }

  int _state = 0xFFFFFFFF;

  /// Adds [bytes] to the checksum.
  void add(List<int> bytes) {
    var c = _state;
    for (final byte in bytes) {
      c = _table[(c ^ byte) & 0xFF] ^ (c >> 8);
    }
    _state = c;
  }

  /// The checksum of every byte added so far, an unsigned 32-bit number.
  int get value => (_state ^ 0xFFFFFFFF) & 0xFFFFFFFF;
}
