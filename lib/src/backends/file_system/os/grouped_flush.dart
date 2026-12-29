import 'dart:async';
import 'dart:io' show FileSystemException;

/// Makes the flushes that wait for the disk together share one call.
///
/// A flush that is asked for while none runs is made at once, alone: nobody
/// waits for company. One that is asked for while another runs waits for its
/// end, and then all that waited are made as one group.
final class GroupedFlush<J> {
  /// Flushes made by [_run], which makes one group and answers a result for
  /// each of its jobs, in their order: null, or the failure of that job alone.
  /// When it throws, every job of the group fails with that error.
  GroupedFlush(this._run);

  final Future<List<FileSystemException?>> Function(List<J> jobs) _run;
  List<(J, Completer<FileSystemException?>)> _waiting = [];
  bool _busy = false;

  /// Flushes [job], and throws its failure.
  Future<void> add(J job) async {
    final done = Completer<FileSystemException?>();
    _waiting.add((job, done));
    if (!_busy) unawaited(_flushAll());
    final failure = await done.future;
    if (failure != null) throw failure;
  }

  Future<void> _flushAll() async {
    _busy = true;
    while (_waiting.isNotEmpty) {
      final group = _waiting;
      _waiting = [];
      try {
        final results = await _run([for (final (job, _) in group) job]);
        for (final (i, (_, done)) in group.indexed) {
          done.complete(results[i]);
        }
      } catch (error, stack) {
        for (final (_, done) in group) {
          if (!done.isCompleted) done.completeError(error, stack);
        }
      }
    }
    _busy = false;
  }
}
