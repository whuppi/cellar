import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/backend.dart';

/// The longest a step of a check waits for the stack before the check fails.
const Duration sameKeyBound = Duration(seconds: 10);

/// A streamed write that a check feeds by hand.
///
/// The write starts when the object is made. [outcome] completes with the
/// error the write ended with, or null.
final class StreamedWrite {
  /// Starts a streamed write of [bytes] to [key] on [backend]; no byte
  /// reaches it before [feedFirstHalf] or [finish].
  StreamedWrite(
    StorageBackend backend,
    String key,
    this.bytes, {
    required String type,
    required Map<String, String> metadata,
    required this.reportsProgress,
  }) {
    outcome = backend
        .writeStream(
          key,
          _body(),
          WriteOptions(
            contentType: type,
            metadata: metadata,
            onProgress: (done, _) {
              _seen = done;
              final wake = _wake;
              if (wake != null && !wake.isCompleted) wake.complete();
            },
          ),
        )
        .then<Object?>((_) => null, onError: (Object error) => error);
  }

  /// What the write sends in all.
  final Uint8List bytes;

  /// Whether the backend reports progress; when not, [feedFirstHalf] returns
  /// once the writer has asked for more, without waiting for its report.
  final bool reportsProgress;

  /// Asked for a feed or a finish.
  final Completer<void> _begin = Completer<void>();

  /// Asked for the finish.
  final Completer<void> _rest = Completer<void>();

  /// The writer has asked for the chunk after the first half.
  final Completer<void> _askedForMore = Completer<void>();

  /// The error the write ended with, or null; completes when the write ends.
  late final Future<Object?> outcome;
  int _seen = 0;
  Completer<void>? _wake;

  int get _half => bytes.length ~/ 2;
  bool _halved = false;

  Stream<List<int>> _body() async* {
    await _begin.future;
    if (!_halved) {
      yield bytes;
      return;
    }
    yield bytes.sublist(0, _half);
    // Runs only once the writer wants the next chunk: a writer that holds its
    // subscription paused while it works keeps this generator at the yield.
    if (!_askedForMore.isCompleted) _askedForMore.complete();
    await _rest.future;
    yield bytes.sublist(_half);
  }

  /// Sends the first half and returns once the writer has been given it and
  /// has asked for more, or the write ended on the first half.
  Future<void> feedFirstHalf() async {
    _halved = true;
    _begin.complete();
    await Future.any<void>([_askedForMore.future, outcome.then<void>((_) {})])
        .timeout(sameKeyBound);
    if (!reportsProgress) return;
    while (_seen < _half) {
      _wake = Completer<void>();
      await _wake!.future.timeout(sameKeyBound);
    }
  }

  /// Sends what is left (all of it when no half was sent) and ends the
  /// stream. Returns the error the write ended with, or null.
  Future<Object?> finish() => finishLater().timeout(sameKeyBound);

  /// Sends what is left and ends the stream, and returns the future of the
  /// write's outcome: for a write that cannot end yet.
  Future<Object?> finishLater() {
    if (!_begin.isCompleted) _begin.complete();
    if (!_rest.isCompleted) _rest.complete();
    return outcome;
  }
}
