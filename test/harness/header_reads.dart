import 'dart:typed_data';

import 'package:cellar/backend.dart';

/// A store that counts the ranged reads of an encryptor's header: from byte 0,
/// as long as the header. It changes nothing else.
final class HeaderReads extends ForwardingBackend {
  HeaderReads(super.inner, this._headerSize);

  final int _headerSize;

  /// The header reads so far.
  int count = 0;

  @override
  BackendCapabilities get capabilities => inner.capabilities;

  @override
  Future<Uint8List> readRange(
    String key, {
    required int start,
    required int length,
  }) {
    if (start == 0 && length == _headerSize) count++;
    return super.readRange(key, start: start, length: length);
  }
}
