// vm-only: isolates, for the tests of what an isolate that is killed leaves.
import 'dart:async';
import 'dart:isolate';

/// An isolate that has done its work, holds what the work answered, and does
/// nothing more: the only kind that a test under JIT may kill.
///
/// Before Dart 3.15 the VM crashes when a kill lands inside
/// `NativeFinalizer.attach` (https://github.com/dart-lang/sdk/issues/64897),
/// and every lock of the filesystem attaches one. An isolate at rest is in no
/// such call. Kills at random moments are for a compiled program, see
/// killed_locks.dart.
final class RestingIsolate {
  RestingIsolate._(this._isolate, this._gone);

  final Isolate _isolate;
  final Future<void> _gone;

  /// Runs [work] on [job] in an isolate of its own, and completes when its
  /// answer is there and the isolate rests. An error of [work] ends the isolate
  /// and fails this call.
  static Future<RestingIsolate> after<T>(
    Future<Object> Function(T job) work,
    T job,
  ) async {
    final word = ReceivePort();
    final exit = ReceivePort();
    final gone = exit.first;
    final isolate = await Isolate.spawn(
      _workAndRest<T>,
      (word.sendPort, work, job),
      onError: word.sendPort,
      onExit: exit.sendPort,
      errorsAreFatal: true,
    );
    final said = await word.first;
    if (said != _rests) throw StateError('the work failed: $said');
    return RestingIsolate._(isolate, gone);
  }

  /// Kills the isolate, and completes when it is gone.
  Future<void> killAtRest() {
    _isolate.kill(priority: Isolate.immediate);
    return _gone;
  }
}

const _rests = 'rests';

/// What the work answered. A top-level variable, so that no collection finds it
/// before the isolate is gone.
Object? _held;

Future<void> _workAndRest<T>(
  (SendPort, Future<Object> Function(T), T) order,
) async {
  final (word, work, job) = order;
  _held = await work(job);
  final never = ReceivePort();
  word.send(_rests);
  await never.first;
  throw StateError('$_held was let go');
}
