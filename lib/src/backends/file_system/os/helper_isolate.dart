import 'dart:async';
import 'dart:io' show FileSystemException;
import 'dart:isolate';

/// Runs synchronous native I/O away from the caller's isolate.
///
/// A native call (an FFI call into the system) runs on the thread that makes
/// it, so a flush or a read made on the caller's isolate holds that isolate
/// until the disk answers. Every synchronous disk call cellar makes goes
/// through [run] instead, and runs on one long-lived helper isolate.
///
/// The helper keeps the process alive only while a call waits for its answer.
/// A program that never disposes its store ends when its own work ends, and the
/// helper ends with the isolate that started it.
///
/// Locks are the exception: their calls never wait, so the caller's isolate
/// makes them itself, and the lock ends with that isolate.
abstract interface class HelperIsolate {
  /// Runs [call] on the helper isolate and answers its value or its error.
  ///
  /// [call] must be synchronous and capture only values that can be sent
  /// between isolates of one group: paths, numbers, lists. Fails with
  /// [HelperEnded] when the helper ends before it answers.
  Future<R> run<R>(R Function() call);

  /// Adds one user: the helper stays up while any user holds it.
  void acquire();

  /// Removes one user. With none left, the helper answers every call already
  /// sent, then exits, and nothing of it keeps the process alive.
  Future<void> release();

  /// Kills the helper at once, failing its waiting calls: a helper that dies.
  Future<void> killForTesting();
}

/// The helper of a call that waits is gone: it ended or was killed, and
/// whether the call was made is not known. It is a failure of the disk's
/// calls like any other, so the backend types it as one.
final class HelperEnded extends FileSystemException {
  /// [message] says how the helper ended.
  const HelperEnded(super.message);
}

/// The native I/O helper of this isolate: each isolate that uses cellar starts
/// one of its own.
final HelperIsolate helperIsolate = _SharedHelperIsolate();

final class _SharedHelperIsolate implements HelperIsolate {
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
    this._ports,
    this._answers,
    this._exits,
    this._errors,
  );

  final Isolate _isolate;
  final SendPort _requests;

  /// The ports the helper answers on, as the raw ports that say whether they
  /// keep this isolate alive (see [_keepAlive]).
  final List<RawReceivePort> _ports;
  final ReceivePort _answers;
  final ReceivePort _exits;
  final ReceivePort _errors;
  final Map<int, Completer<Object?>> _pending = {};
  final Completer<void> _exited = Completer<void>();
  int _nextId = 0;

  /// True once the helper stopped taking calls or exited.
  bool gone = false;

  static Future<_Helper> spawn() async {
    final ports = [for (var i = 0; i < 3; i++) RawReceivePort()];
    final [answers, exits, errors] = [
      for (final port in ports) ReceivePort.fromRawReceivePort(port),
    ];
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
    // The helper's own port keeps it alive, so it must hear that this isolate
    // is gone: on a dispose that never came, or a kill.
    Isolate.current.addOnExitListener(requests, response: const [_stopId]);
    final helper = _Helper._(isolate, requests, ports, answers, exits, errors);
    answers.listen(helper._answer);
    errors.listen(
      (_) => helper._fail(const HelperEnded('native I/O helper failed')),
    );
    exits.listen(
      (_) => helper._closed(const HelperEnded('native I/O helper exited')),
    );
    helper._keepAlive();
    return helper;
  }

  /// Keeps this isolate alive while an answer is owed: a call that waits, or
  /// the exit a [stop] waits for. An idle helper holds nothing open.
  void _keepAlive() {
    final owed = _pending.isNotEmpty || gone;
    for (final port in _ports) {
      port.keepIsolateAlive = owed;
    }
  }

  Future<Object?> call(Object? Function() call) {
    if (gone) {
      return Future.error(const HelperEnded('native I/O helper stopped'));
    }
    final id = _nextId++;
    final completer = Completer<Object?>();
    _pending[id] = completer;
    _keepAlive();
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
      _keepAlive();
      _requests.send(const [_stopId]);
    }
    return _exited.future;
  }

  void kill() {
    gone = true;
    _keepAlive();
    _isolate.kill(priority: Isolate.immediate);
  }

  void _answer(Object? message) {
    final answer = message! as List<Object?>;
    final completer = _pending.remove(answer[0]! as int);
    _keepAlive();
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
    Isolate.current.removeOnExitListener(_requests);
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
