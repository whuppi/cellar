import 'dart:math';

final Random _secure = Random.secure();

/// A new rev: an opaque token that a commit writes with its object, and that an
/// etag compares for equality only. It is `r` and 128 random bits as 32
/// lowercase hex digits on the filesystem and IndexedDB; the part store writes
/// 24.
///
/// The bits are the whole protection: two states of one key share a rev with a
/// chance of about n²/2^129 after n commits of that key.
String newRev() {
  final digits = StringBuffer('r');
  for (var i = 0; i < 16; i++) {
    digits.write(_secure.nextInt(256).toRadixString(16).padLeft(2, '0'));
  }
  return digits.toString();
}
