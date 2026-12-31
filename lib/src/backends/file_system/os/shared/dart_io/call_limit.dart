/// How many long file calls run at a time.
///
/// `dart:io` makes its asynchronous file calls on threads of its own, at most
/// 32 for the process, and a call that finds none free waits for one. Calls
/// that move many bytes can take all of them, and then a look at one small file
/// waits until they end. So a long call takes one of a few places first, and
/// the threads that are left answer the short calls.
library;

import 'dart:async';
import 'dart:collection';

/// A call that moves more bytes than this is a long call. It is the length of
/// one slice of a body: what the store hands the disk in one write.
const int directLength = 256 * 1024;

/// The long calls that run at a time. `dart:io` has 32 threads, so 24 are left
/// for short calls. Measured on a Mac beside 40 streams of 4 MiB: 95 of 100
/// quick reads were answered within 3.3 ms without a limit, and within 1.0 ms
/// with this one.
const int longCallsAtOnce = 8;

/// The limit every file store of this isolate shares, since each bucket has a
/// port of its own and they all share the threads.
final CallLimit sharedCallLimit = CallLimit(longCallsAtOnce);

/// Places for long calls, given in the order they are asked for.
///
/// A place is held for one piece of work on the disk: one read or write of a
/// stream, one copy. What holds a place never asks for another before it gives
/// its own back, so no call waits for one that waits for it, also with one
/// place.
final class CallLimit {
  /// A limit of [_atOnce] calls at a time.
  CallLimit(this._atOnce) : assert(_atOnce > 0, 'a limit of no calls');

  final int _atOnce;
  int _held = 0;
  final Queue<Completer<void>> _waiting = Queue();

  /// Runs [call] once there is a place for it, and answers as it does. [call]
  /// makes calls of `dart:io` alone, and nothing that asks this limit.
  Future<T> run<T>(Future<T> Function() call) async {
    await _enter();
    try {
      return await call();
    } finally {
      _leave();
    }
  }

  /// Runs a [call] that moves [bytes] bytes: with a place when that makes it a
  /// long one (see [directLength]), else at once.
  Future<T> runMoving<T>(int bytes, Future<T> Function() call) =>
      bytes > directLength ? run(call) : call();

  /// The events of [source], a listing of `dart:io`, which holds a place while
  /// it runs and none while its listener pauses.
  ///
  /// `dart:io` lists in batches of names and has the next batch made while it
  /// hands over the last, so a listing that is paused may have one batch still
  /// under way. What has arrived by then is handed over before a place is asked
  /// for again.
  Stream<T> listing<T>(Stream<T> source) => _Listing(this, source).events;

  Future<void> _enter() {
    if (_held < _atOnce) {
      _held++;
      return Future<void>.value();
    }
    final place = Completer<void>();
    _waiting.add(place);
    return place.future;
  }

  void _leave() {
    // The place goes from hand to hand: a call that comes now finds none free.
    if (_waiting.isEmpty) {
      _held--;
    } else {
      _waiting.removeFirst().complete();
    }
  }
}

/// One listing under a [CallLimit]. It keeps what arrived while the listener
/// paused, so that a listener that pauses at every name asks for one place a
/// batch, and never waits for a place to get a name that is here.
final class _Listing<T> {
  _Listing(this._limit, this._source);

  final CallLimit _limit;
  final Stream<T> _source;
  late final StreamController<T> _out = StreamController<T>(
    sync: true,
    onListen: _run,
    onPause: () => scheduleMicrotask(_rest),
    onResume: () => scheduleMicrotask(_handOver),
    onCancel: _cancel,
  );
  final Queue<void Function()> _arrived = Queue();
  StreamSubscription<T>? _listed;

  /// Whether a place is asked for and not given yet.
  bool _asking = false;

  /// Whether the source runs, which is when this listing holds a place.
  bool _running = false;
  bool _handing = false;
  bool _ended = false;
  bool _cancelled = false;

  Stream<T> get events => _out.stream;

  Future<void> _run() async {
    if (_asking) return;
    _asking = true;
    await _limit._enter();
    _asking = false;
    if (_cancelled || _out.isPaused) return _limit._leave();
    _running = true;
    if (_listed case final listed?) return listed.resume();
    _listed = _source.listen(
      (event) => _arrive(() => _out.add(event)),
      onError: (Object error, StackTrace stack) =>
          _arrive(() => _out.addError(error, stack)),
      onDone: () {
        _ended = true;
        _stop();
        _arrive(_out.close);
      },
    );
  }

  void _arrive(void Function() event) {
    _arrived.add(event);
    _handOver();
  }

  void _handOver() {
    if (_handing) return;
    _handing = true;
    while (_arrived.isNotEmpty && !_out.isPaused && !_cancelled) {
      _arrived.removeFirst()();
    }
    _handing = false;
    if (_ended || _running || _out.isPaused || _cancelled) return;
    unawaited(_run());
  }

  /// Stops the source, once the names that arrived with the one its listener
  /// paused at are here.
  void _rest() {
    if (!_out.isPaused || !_running) return;
    _listed!.pause();
    _stop();
  }

  void _stop() {
    if (!_running) return;
    _running = false;
    _limit._leave();
  }

  Future<void> _cancel() async {
    _cancelled = true;
    _arrived.clear();
    try {
      await _listed?.cancel();
    } finally {
      _stop();
    }
  }
}
