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

  static final List<Uint32List> _tables = _buildTables();

  /// Table `t` holds what a byte does to the state once `t` more bytes have
  /// followed it, so eight bytes are looked up at once.
  static List<Uint32List> _buildTables() {
    final tables = [for (var t = 0; t < 8; t++) Uint32List(256)];
    for (var n = 0; n < 256; n++) {
      var c = n;
      for (var k = 0; k < 8; k++) {
        c = c & 1 == 1 ? 0xEDB88320 ^ (c >> 1) : c >> 1;
      }
      tables[0][n] = c;
    }
    for (var t = 1; t < 8; t++) {
      for (var n = 0; n < 256; n++) {
        final before = tables[t - 1][n];
        tables[t][n] = tables[0][before & 0xFF] ^ (before >> 8);
      }
    }
    return tables;
  }

  int _state = 0xFFFFFFFF;

  /// Adds [bytes] to the checksum.
  void add(List<int> bytes) {
    // Two loops: one that takes any list is over ten times slower for bytes in
    // a browser, once it has met a second kind of list.
    if (bytes is Uint8List) return _addBytes(bytes);
    final table = _tables[0];
    var c = _state;
    for (final byte in bytes) {
      c = table[(c ^ byte) & 0xFF] ^ (c >> 8);
    }
    _state = c;
  }

  void _addBytes(Uint8List bytes) {
    final [t0, t1, t2, t3, t4, t5, t6, t7] = _tables;
    final length = bytes.length;
    var c = _state;
    var i = 0;
    for (; i + 8 <= length; i += 8) {
      c =
          t7[(c ^ bytes[i]) & 0xFF] ^
          t6[((c >> 8) ^ bytes[i + 1]) & 0xFF] ^
          t5[((c >> 16) ^ bytes[i + 2]) & 0xFF] ^
          t4[((c >> 24) ^ bytes[i + 3]) & 0xFF] ^
          t3[bytes[i + 4]] ^
          t2[bytes[i + 5]] ^
          t1[bytes[i + 6]] ^
          t0[bytes[i + 7]];
    }
    for (; i < length; i++) {
      c = t0[(c ^ bytes[i]) & 0xFF] ^ (c >> 8);
    }
    _state = c;
  }

  /// The checksum of every byte added so far, an unsigned 32-bit number.
  int get value => (_state ^ 0xFFFFFFFF) & 0xFFFFFFFF;
}
