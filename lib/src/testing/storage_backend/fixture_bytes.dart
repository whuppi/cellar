import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

/// The bytes of [text], as UTF-8.
Uint8List bytes(String text) => Uint8List.fromList(utf8.encode(text));

/// [n] bytes that count up and wrap at 256, so a read tells them apart.
Uint8List sized(int n) =>
    Uint8List.fromList(List<int>.generate(n, (i) => i & 0xFF));

/// The bytes a stream yields, joined in order.
Future<Uint8List> drain(Stream<List<int>> s) async {
  final out = BytesBuilder(copy: false);
  await for (final chunk in s) {
    out.add(chunk);
  }
  return out.takeBytes();
}
