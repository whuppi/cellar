import 'dart:async';
import 'dart:isolate';

/// Runs synchronous native I/O away from the caller's isolate.
///
/// A native call (an FFI call into the system) runs on the thread that makes
/// it, so a flush or a read made on the caller's isolate holds that isolate
/// until the disk answers. Every synchronous disk call cellar makes goes
/// through [run] instead, and runs on one long-lived helper isolate.
///
/// Locks are the exception: a lock belongs to the isolate that holds it, so
/// lock files are opened and locked by their owner.
abstract interface class NativeIo {
  /// Runs [call] on the helper isolate and answers its value or its error.
  ///
  /// [call] must be synchronous and capture only values that can be sent
  /// between isolates of one group: paths, numbers, lists.
  Future<R> run<R>(R Function() call);

  /// Adds one user: the helper stays up while any user holds it.
  void acquire();

  /// Removes one user. With none left, the helper answers every call already
  /// sent, then exits, and nothing of it keeps the process alive.
  Future<void> release();

  /// Kills the helper at once, failing its waiting calls: a helper that dies.
  Future<void> killForTesting();
}

/// The process-wide native I/O helper.
final NativeIo nativeIo = _SharedNativeIo();

final class _SharedNativeIo implements NativeIo {
  int _users = 0;

  /// The helper that takes new calls, or null when none runs.
  _Helper? _current;

  /// The start in progress: calls that arrive meanwhile wait on it, so one
  /// helper is spawned at a time.
  Future<_Helper>? _starting;

  @override
  void acquire() => _users++;

  @override
  Future<void> release() async {
    if (_users > 0) _users--;
    if (_users != 0) return;
    final helper = _current ?? await _starting;
    if (helper == null || _users != 0) return;
    if (identical(_current, helper)) _current = null;
    await helper.stop();
  }

  @override
  Future<void> killForTesting() async {
    final helper = _current;
    _current = null;
    helper?.kill();
  }

  @override
  Future<R> run<R>(R Function() call) async {
    final temporary = _users == 0;
    if (temporary) acquire();
    try {
      final helper = await _helper();
      return await helper.call(call) as R;
    } finally {
      if (temporary) await release();
    }
  }

  Future<_Helper> _helper() {
    final current = _current;
    if (current != null && !current.gone) return Future.value(current);
    return _starting ??= _Helper.spawn()
        .then((helper) {
          _current = helper;
          return helper;
        })
        .whenComplete(() => _starting = null);
  }
}

/// One helper isolate, with its own ports and its own waiting calls: when it
/// exits or dies, it fails only the calls sent to it.
final class _Helper {
  _Helper._(
    this._isolate,
    this._requests,
    this._answers,
    this._exits,
    this._errors,
  );

  final Isolate _isolate;
  final SendPort _requests;
  final ReceivePort _answers;
  final ReceivePort _exits;
  final ReceivePort _errors;
  final Map<int, Completer<Object?>> _pending = {};
  final Completer<void> _exited = Completer<void>();
  int _nextId = 0;

  /// True once the helper stopped taking calls or exited.
  bool gone = false;

  static Future<_Helper> spawn() async {
    final answers = ReceivePort();
    final exits = ReceivePort();
    final errors = ReceivePort();
    final ready = ReceivePort();
    final Isolate isolate;
    try {
      isolate = await Isolate.spawn(
        _helperMain,
        [ready.sendPort, answers.sendPort],
        onExit: exits.sendPort,
        onError: errors.sendPort,
        debugName: 'cellar-native-io',
      );
    } catch (error, stack) {
      answers.close();
      exits.close();
      errors.close();
      ready.close();
      Error.throwWithStackTrace(error, stack);
    }
    final requests = await ready.first as SendPort;
    ready.close();
    final helper = _Helper._(isolate, requests, answers, exits, errors);
    answers.listen(helper._answer);
    errors.listen((_) => helper._fail(StateError('native I/O helper failed')));
    exits.listen((_) => helper._closed(StateError('native I/O helper exited')));
    return helper;
  }

  Future<Object?> call(Object? Function() call) {
    if (gone) {
      return Future.error(StateError('native I/O helper stopped'));
    }
    final id = _nextId++;
    final completer = Completer<Object?>();
    _pending[id] = completer;
    _requests.send([id, call]);
    return completer.future;
  }

  /// Sends the stop behind every call already sent, and completes when the
  /// helper has answered them and exited. A native call cannot be
  /// interrupted, so killing the helper would only lose the answer of a flush
  /// or a rename that happened.
  Future<void> stop() {
    if (!gone) {
      gone = true;
      _requests.send(const [_stopId]);
    }
    return _exited.future;
  }

  void kill() {
    gone = true;
    _isolate.kill(priority: Isolate.immediate);
  }

  void _answer(Object? message) {
    final answer = message! as List<Object?>;
    final completer = _pending.remove(answer[0]! as int);
    if (completer == null) return;
    if (answer[1]! as bool) {
      completer.complete(answer[2]);
    } else {
      completer.completeError(
        answer[2]!,
        StackTrace.fromString(answer[3]! as String),
      );
    }
  }

  void _fail(Object error) {
    gone = true;
    final waiting = _pending.values.toList();
    _pending.clear();
    for (final completer in waiting) {
      completer.completeError(error);
    }
  }

  void _closed(Object error) {
    _fail(error);
    _answers.close();
    _exits.close();
    _errors.close();
    if (!_exited.isCompleted) _exited.complete();
  }
}

const int _stopId = -1;

void _helperMain(List<Object?> message) {
  final ready = message[0]! as SendPort;
  final answers = message[1]! as SendPort;
  final requests = ReceivePort();
  ready.send(requests.sendPort);
  requests.listen((message) {
    final request = message! as List<Object?>;
    final id = request[0]! as int;
    if (id == _stopId) {
      // Every call sent before the stop has been answered: ports are handled
      // in order. Closing the last port lets the isolate exit.
      requests.close();
      return;
    }
    try {
      final result = (request[1]! as Function)();
      // The callback is synchronous by contract; a Future here is a caller
      // error, not a disk operation the helper may leave pending.
      if (result is Future) {
        throw StateError('native I/O callback returned a Future');
      }
      answers.send([id, true, result]);
    } catch (error, stack) {
      answers.send([id, false, error, '$stack']);
    }
  });
}
