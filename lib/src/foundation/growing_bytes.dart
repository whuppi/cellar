import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/src/foundation/bytes_in_turns.dart';
import 'package:meta/meta.dart';

/// Test hook: hears of each list that a [GrowingBytes] makes. Null outside tests.
@visibleForTesting
void Function(Uint8List part)? debugGrowingPart;

/// A body that is put together from pieces as they come, each copied to its
/// place at once, so that no more than one piece is alive beside it.
///
/// Pieces kept until the end would all be live at one time: a garbage
/// collection copies what is live, and holds every isolate of the group while it
/// does.
final class GrowingBytes {
  /// A body thought to be [_expected] bytes long. That may be a store's claim, so
  /// no more than [_mostAhead] bytes are made before the pieces come that fill
  /// them.
  GrowingBytes(this._expected);

  static const int _mostAhead = 16 * 1024 * 1024;

  final int _expected;
  final List<Uint8List> _parts = [];
  int _length = 0;

  /// How many bytes of the last part are filled.
  int _filled = 0;

  /// The lists that hold the bytes so far, for a caller that has to overwrite
  /// them. None once [take] has answered them.
  Iterable<Uint8List> get held => _parts;

  /// Copies [piece] behind the bytes so far. The caller may change it afterwards.
  Future<void> add(Uint8List piece) async {
    for (var at = 0; at < piece.length;) {
      if (_parts.isEmpty || _filled == _parts.last.length) {
        final left = max(_expected - _length, piece.length - at);
        _parts.add(listLike(piece, min(left, _mostAhead)));
        _filled = 0;
        debugGrowingPart?.call(_parts.last);
      }
      final part = _parts.last;
      final count = min(piece.length - at, part.length - _filled);
      await fillInTurns(part, _filled, piece, at, count);
      at += count;
      _filled += count;
      _length += count;
    }
  }

  /// The whole body, which is then the caller's. Several parts are joined, and
  /// stay [held].
  Future<Uint8List> take() async {
    if (_parts.isEmpty) return Uint8List(0);
    if (_parts.length == 1 && _filled == _parts.single.length) {
      return _parts.removeLast();
    }
    final whole = listLike(_parts.first, _length);
    var at = 0;
    for (final part in _parts) {
      final count = min(part.length, _length - at);
      await fillInTurns(whole, at, part, 0, count);
      at += count;
    }
    return whole;
  }
}
