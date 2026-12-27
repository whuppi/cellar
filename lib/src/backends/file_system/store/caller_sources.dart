import 'dart:async';

/// The streams callers gave to writes that are being filled.
///
/// A source is the caller's: one that never ends, or never emits, touches no
/// file of the store. So a dispose that stops waiting lets go of each, and a
/// write then waits only for the file call it is in.
final class CallerSources {
  final Set<void Function()> _taken = {};
  Object? _gone;

  /// The events of [source], until [letGo]. An error of the source passes on as
  /// it is.
  Stream<List<int>> carry(Stream<List<int>> source) {
    StreamSubscription<List<int>>? input;
    var cancelled = false;
    final released = Completer<void>();
    late final StreamController<List<int>> out;

    // Nobody waits for this cancel: it is the caller's, and may never complete.
    void end() {
      input?.cancel().ignore();
      input = null;
      if (!released.isCompleted) released.complete();
      if (cancelled || out.isClosed) return;
      out.addError(_gone!);
      out.close().ignore();
    }

    void listen() {
      if (_gone != null) return end();
      _taken.add(end);
      try {
        input = source.listen(
          out.add,
          onError: out.addError,
          onDone: () => out.close().ignore(),
        );
      } catch (error, stack) {
        // A stream that has a listener already: the write fails with it.
        out.addError(error, stack);
        out.close().ignore();
      }
    }

    // A cancel of the write's own is waited for, but no longer than letGo.
    Future<void> cancel() async {
      cancelled = true;
      final from = input;
      input = null;
      try {
        if (from != null) await Future.any([from.cancel(), released.future]);
      } finally {
        _taken.remove(end);
      }
    }

    out = StreamController(
      sync: true,
      onListen: listen,
      onPause: () => input?.pause(),
      onResume: () => input?.resume(),
      onCancel: cancel,
    );
    return out.stream;
  }

  /// Lets go of every source, now and of each that is taken later: it is
  /// cancelled, no further chunk of it is taken, and its write fails with
  /// [error].
  void letGo(Object error) {
    if (_gone != null) return;
    _gone = error;
    for (final end in _taken.toList()) {
      end();
    }
  }
}
