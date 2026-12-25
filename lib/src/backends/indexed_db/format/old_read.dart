/// The read of one old object, from its first byte to its close.
library;

import 'dart:async';
import 'dart:math' show min;
import 'dart:typed_data';

import 'package:cellar/src/backends/indexed_db/format/old_objects.dart';

/// A read of one old object under the shared lease that the engine's openRead
/// took. The rows of a removed object stay while the lease is held, and an
/// object that is one row is read from the browser once, at [begin]; so a read
/// that has started finishes on the object it started on, even when its key is
/// changed meanwhile. [close] gives the lease up.
final class OldRead {
  /// A read of [object] whose bytes from a start to the end are the stream of
  /// [_open]. [_checked] runs each read of them, and [_letGo] ends the lease.
  /// The bytes end at [_limit], or, with none, where the object's rows end: the
  /// size an old record states can be a caller's own metadata, so a read of the
  /// whole object does not go by it.
  OldRead(this.object, this._open, this._checked, this._letGo, this._limit);

  /// The object the read is of, as it was when the lease was taken.
  final OldObject object;
  final Stream<Uint8List> Function(int start) _open;
  final Future<Uint8List> Function(Future<Uint8List> Function() read) _checked;
  final Future<void> Function() _letGo;
  final int? _limit;

  StreamIterator<Uint8List>? _pieces;

  /// The bytes of the last piece that no part has taken yet.
  Uint8List? _left;

  /// Where the next byte of [_left] and [_pieces] stands in the object.
  int _at = 0;
  bool _closed = false;

  /// Reads the first piece at [start], before the caller hands out a byte: an
  /// object that is gone by now fails here, and the caller looks its key up
  /// again.
  Future<void> begin(int start) async {
    if (_isPast(start)) return;
    await _checked(() async {
      await _seek(start);
      _left = await _next();
      return Uint8List(0);
    });
  }

  bool _isPast(int start) {
    final limit = _limit;
    return limit != null && start >= limit;
  }

  /// The bytes `[start, start+length)` of the object, fewer where it ends. Parts
  /// asked for in order read each piece once.
  Future<Uint8List> part(int start, int length) async {
    if (_closed) throw StateError('the read of ${object.key} is closed');
    if (_isPast(start) || length <= 0) return Uint8List(0);
    final end = min(start + length, _limit ?? start + length);
    return _checked(() async {
      if (_pieces == null || _at != start) await _seek(start);
      final builder = BytesBuilder(copy: false);
      while (_at < end) {
        final piece = _left ?? await _next();
        _left = null;
        if (piece == null) break;
        final take = min(piece.length, end - _at);
        if (take == piece.length) {
          builder.add(piece);
        } else {
          // A copy: a view would hand out the whole piece's buffer.
          builder.add(piece.sublist(0, take));
          _left = Uint8List.sublistView(piece, take);
        }
        _at += take;
      }
      return builder.takeBytes();
    });
  }

  Future<void> _seek(int start) async {
    final before = _pieces;
    _pieces = null;
    _left = null;
    await before?.cancel();
    _pieces = StreamIterator(_open(start));
    _at = start;
  }

  /// [pieces] without their first [count] bytes.
  static Stream<Uint8List> without(Stream<Uint8List> pieces, int count) async* {
    var left = count;
    await for (final piece in pieces) {
      if (left >= piece.length) {
        left -= piece.length;
      } else {
        yield left == 0 ? piece : Uint8List.sublistView(piece, left);
        left = 0;
      }
    }
  }

  /// The next piece, or null at the end. A piece that failed ends the pieces,
  /// so a later part opens them again.
  Future<Uint8List?> _next() async {
    final pieces = _pieces!;
    _pieces = null;
    final more = await pieces.moveNext();
    _pieces = pieces;
    return more ? pieces.current : null;
  }

  /// Gives the lease up. Idempotent.
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    final pieces = _pieces;
    _pieces = null;
    _left = null;
    try {
      await pieces?.cancel();
    } finally {
      await _letGo();
    }
  }
}
