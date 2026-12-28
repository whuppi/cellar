import 'dart:js_interop';
import 'dart:typed_data';

import 'package:cellar/src/foundation/chunk_buffer/chunk_buffer.dart';
import 'package:web/web.dart' as web;

/// The most bytes a part has that is stored as bytes in its row. A larger part
/// is a Blob, which a browser keeps as a file of its own.
///
/// A file for each small object is dear: a write of one takes about five times
/// as long, and Chrome before 120 reads the size of every such file of the
/// origin after each transaction, a read included, so every call gets slower
/// with every object stored. The limit is under the 64 KiB from which Chrome
/// moves the bytes of a row into a file by itself. It may change in any build,
/// up to the format's `inlinePartCeiling`.
const int inlinePartLimit = 48 * 1024;

/// One part of a stored body: the bytes themselves or a Blob of them. Which of
/// the two a part is was the choice of the build that wrote it; a reader takes
/// both at any size.
final class PartBody {
  PartBody._(this._bytes, this._blob);

  /// The part that [pieces] make, [size] bytes in all.
  factory PartBody.of(List<Uint8List> pieces, int size) {
    if (size > inlinePartLimit) {
      return PartBody._(
        null,
        web.Blob(<web.BlobPart>[for (final piece in pieces) piece.toJS].toJS),
      );
    }
    // A list of its own: a row keeps the whole buffer under a view.
    final bytes = newChunkBuffer(size);
    var offset = 0;
    for (final piece in pieces) {
      fillChunkBuffer(bytes, offset, piece, 0, piece.length);
      offset += piece.length;
    }
    return PartBody._(bytes, null);
  }

  /// The part a row holds as [value], or null when it is no part.
  static PartBody? stored(JSAny? value) {
    if (value.isA<JSUint8Array>()) {
      return PartBody._((value! as JSUint8Array).toDart, null);
    }
    if (value.isA<web.Blob>()) return PartBody._(null, value! as web.Blob);
    return null;
  }

  final Uint8List? _bytes;
  final web.Blob? _blob;

  /// How many bytes the part has.
  int get size => _bytes?.length ?? _blob!.size;

  /// The value of the part's row.
  JSAny get value => _bytes?.toJS ?? _blob!;

  /// The part as a piece of a larger Blob.
  web.BlobPart get blobPart => _bytes?.toJS ?? _blob!;

  /// The Blob a large part is, or null for a part that is bytes.
  web.Blob? get blob => _blob;

  /// The bytes from [start] to [end], or to the last one.
  Future<Uint8List> read([int start = 0, int? end]) async {
    final bytes = _bytes;
    if (bytes != null) return bytes.sublist(start, end);
    var blob = _blob!;
    if (start != 0 || end != null) blob = blob.slice(start, end ?? blob.size);
    return (await blob.arrayBuffer().toDart).toDart.asUint8List();
  }

  /// The part as a row of another object may hold it. A stored Blob put into
  /// another row shares the first row's data on disk in Safari, which deleting
  /// the first row then takes away; bytes are copied by the put itself.
  /// [bytes] reads the part in place of [read].
  Future<PartBody> owned([Future<Uint8List> Function()? bytes]) async {
    if (_blob == null) return this;
    final copied = await (bytes ?? read)();
    return PartBody._(null, web.Blob(<web.BlobPart>[copied.toJS].toJS));
  }
}
