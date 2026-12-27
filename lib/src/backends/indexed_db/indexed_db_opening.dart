import 'dart:async';

import 'package:cellar/src/backends/indexed_db/browser/web_locks_coordination.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/store_access.dart';
import 'package:cellar/src/foundation/callbacks.dart';
import 'package:cellar/src/foundation/clock.dart';
import 'package:meta/meta.dart';
import 'package:web/web.dart' as web;

/// How long a proven hold lasts before the store is reported held, and how
/// often a request that has not been blocked asks the held lock.
const Duration heldAfter = Duration(seconds: 1);

/// The zone value that marks a timer the opening makes. A test lets through
/// exactly the timers that carry it, whatever their stacks hold.
@visibleForTesting
final Object openingTimerKey = Object();

/// Makes one of the opening's timers, in a zone marked with [openingTimerKey].
Timer _openingTimer(Duration duration, void Function() callback) => Zone.current
    .fork(zoneValues: {openingTimerKey: true})
    .run(() => Timer(duration, callback));

/// Makes the opening's periodic timer, in a zone marked with [openingTimerKey].
Timer _openingPeriodic(Duration period, void Function(Timer) callback) => Zone
    .current
    .fork(zoneValues: {openingTimerKey: true})
    .run(() => Timer.periodic(period, callback));

/// The one open request of a database name in this page, while it is pending.
///
/// A hold is proven in one of two ways, and only a proven hold counts: the
/// browser blocked this request (the older tab holds the database), or this
/// request waits behind a request that was blocked. The browser blocks only
/// the first request of several that wait behind an older tab, so a tab that
/// was blocked holds the Web Lock `heldLockName` until its request ends, and a
/// tab still pending after a second asks for that lock. With no lock manager
/// only the first form exists.
///
/// The one-second mark and each call's bound count from the proof. An upgrade
/// that starts ends them: a slow upgrade is not a hold.
final class IndexedDbOpening {
  IndexedDbOpening._(
    this._clock,
    this._locks,
    this._databaseName,
    this._notice,
  ) {
    final locks = _locks;
    if (locks != null) {
      // A question the page refuses, as one that is going away does, proves no
      // hold: the next one asks again.
      _poll = _openingPeriodic(
        heldAfter,
        (_) => unawaited(
          _askHeld(locks).then<void>((_) {}, onError: (Object _) {}),
        ),
      );
    }
  }

  final Clock _clock;
  final web.LockManager? _locks;
  final String _databaseName;
  final void Function()? _notice;
  final Completer<void> _settled = Completer<void>();
  final List<void Function(StoreAccess)> _listeners = [];
  final Map<Duration, Completer<void>> _bounds = {};
  final List<Timer> _boundTimers = [];
  Timer? _poll;
  Timer? _heldTimer;
  Duration _provenAt = Duration.zero;
  bool _proven = false;
  bool _upgrading = false;
  bool _ended = false;
  bool _noticed = false;
  web.AbortController? _holding;
  Future<void> Function()? _releaseHold;
  bool _holdEnded = false;

  final Set<Object> _owners = {};
  int _watchers = 0;

  /// Whether a live backend waits for this request or sent it, or a listener
  /// of the store's changes is subscribed. Without an owner a database
  /// that does not exist yet is not made.
  bool get hasOwner => _owners.isNotEmpty || _watchers > 0;

  /// Makes [owner], a live backend, an owner until [disown].
  void own(Object owner) => _owners.add(owner);

  /// Ends [owner]'s ownership, given by [own].
  void disown(Object owner) => _owners.remove(owner);

  /// Counts [delta] listeners of the store's changes, from [_NameAccess].
  void watch(int delta) => _watchers += delta;

  /// The access of the store while this request is pending.
  StoreAccess access = StoreAccess.free;

  /// Completes when the request ends, by success or failure alike.
  Future<void> get settled => _settled.future;

  /// Completes when the request ends, or fails with a [StoreHeldError] once
  /// [wait] has passed since the hold was proven and the request is pending.
  Future<void> waitFor(Duration wait) {
    if (_settled.isCompleted) return Future<void>.value();
    return Future.any<void>([_settled.future, boundFor(wait)]);
  }

  /// Completes only with a [StoreHeldError], once [wait] has passed since the
  /// hold was proven and the request is still pending.
  Future<void> boundFor(Duration wait) {
    var bound = _bounds[wait];
    if (bound == null) {
      bound = Completer<void>();
      bound.future.ignore();
      _bounds[wait] = bound;
      if (_proven) _armBound(wait, bound);
    }
    return bound.future;
  }

  void _armBound(Duration wait, Completer<void> bound) {
    final remaining = wait - _heldFor;
    if (remaining <= Duration.zero) {
      bound.completeError(StoreHeldError(waited: _heldFor));
      return;
    }
    _boundTimers.add(
      _openingTimer(remaining, () {
        if (bound.isCompleted || _ended) return;
        bound.completeError(StoreHeldError(waited: _heldFor));
      }),
    );
  }

  Duration get _heldFor => _clock.monotonic() - _provenAt;

  /// Hears each change of [access] until it is removed by the returned
  /// function.
  void Function() addListener(void Function(StoreAccess) listener) {
    _listeners.add(listener);
    return () => _listeners.remove(listener);
  }

  /// The browser blocked this request: an older tab holds the database.
  void blocked() {
    _prove();
    _holdLockUntilEnd();
  }

  void _prove() {
    if (_proven || _ended || _upgrading) return;
    _proven = true;
    _provenAt = _clock.monotonic();
    _heldTimer = _openingTimer(heldAfter, _hold);
    for (final entry in _bounds.entries) {
      _armBound(entry.key, entry.value);
    }
  }

  void _hold() {
    if (_ended || _upgrading) return;
    _setAccess(StoreAccess.heldByOlderBuild);
    if (_noticed) return;
    _noticed = true;
    tell(() => _notice?.call());
  }

  Future<void> _askHeld(web.LockManager locks) async {
    if (_ended || _upgrading || _proven) return;
    final release = await holdLock(
      locks,
      heldLockName(_databaseName),
      ifAvailable: true,
      shared: true,
    );
    if (release == null) {
      _prove();
    } else {
      await release();
    }
  }

  /// Takes the held lock, which another tab's request waits for while this
  /// one is blocked. It is given up when the request ends or upgrades.
  void _holdLockUntilEnd() {
    final locks = _locks;
    if (locks == null || _holding != null || _ended) return;
    final abort = web.AbortController();
    _holding = abort;
    unawaited(
      holdLock(
        locks,
        heldLockName(_databaseName),
        signal: abort.signal,
      ).then<void>((release) {
        if (release == null) return;
        if (_holdEnded) {
          unawaited(release());
        } else {
          _releaseHold = release;
        }
      }, onError: (Object error, StackTrace stack) {}),
    );
  }

  void _endHold() {
    _holdEnded = true;
    _holding?.abort();
    final release = _releaseHold;
    _releaseHold = null;
    if (release != null) unawaited(release());
  }

  /// The request reached its upgrade: the older tab has let go, so the hold
  /// is over and nothing further waits for a proof.
  void upgrading() {
    if (_upgrading || _ended) return;
    _upgrading = true;
    _proven = false;
    _stopClocks();
    _endHold();
    if (access != StoreAccess.free) _setAccess(StoreAccess.free);
    _bounds.clear();
  }

  void _stopClocks() {
    _poll?.cancel();
    _heldTimer?.cancel();
    for (final timer in _boundTimers) {
      timer.cancel();
    }
    _boundTimers.clear();
  }

  void _setAccess(StoreAccess next) {
    access = next;
    for (final listener in List.of(_listeners)) {
      listener(next);
    }
  }

  void _end() {
    _ended = true;
    _stopClocks();
    _endHold();
    if (access != StoreAccess.free) _setAccess(StoreAccess.free);
    _settled.complete();
  }
}

final Map<String, IndexedDbOpening> _pending = {};

/// The open request of [databaseName] pending in this page, or null.
IndexedDbOpening? pendingOpenOf(String databaseName) => _pending[databaseName];

/// Runs [request], the one open request of [databaseName] in this page, and
/// completes with its result. Until it ends, [pendingOpenOf] reports it, so
/// another backend on the same database waits for it instead of sending its
/// own. [notice] is told once, when the hold is proven and has lasted a second.
///
/// With [heldWait], the call gives up with a [StoreHeldError] once that much
/// time has passed since the hold was proven, and the request itself goes on
/// until the browser ends it. Without it the call waits as long as the request.
Future<T> runOpenRequest<T>(
  String databaseName,
  Future<T> Function(IndexedDbOpening opening) request, {
  required Clock clock,
  required web.LockManager? locks,
  void Function()? notice,
  Duration? heldWait,
}) {
  final opening = IndexedDbOpening._(clock, locks, databaseName, notice);
  _pending[databaseName] = opening;
  final names = _nameAccessOf(databaseName)..attach(opening);
  final running = request(opening).whenComplete(() {
    opening._end();
    if (identical(_pending[databaseName], opening)) {
      _pending.remove(databaseName);
      names.detach();
    }
  });
  if (heldWait == null) return running;
  final result = Completer<T>();
  unawaited(
    running.then(
      (value) {
        if (!result.isCompleted) result.complete(value);
      },
      onError: (Object error, StackTrace stack) {
        if (!result.isCompleted) result.completeError(error, stack);
      },
    ),
  );
  unawaited(
    opening
        .boundFor(heldWait)
        .then<void>(
          (_) {},
          onError: (Object error, StackTrace stack) {
            if (!result.isCompleted) result.completeError(error, stack);
          },
        ),
  );
  return result.future;
}

final Map<String, _NameAccess> _names = {};

_NameAccess _nameAccessOf(String databaseName) =>
    _names.putIfAbsent(databaseName, _NameAccess.new);

/// The changes of the access of [databaseName]: one event per change, however
/// many backends and listeners there are. A listener is an owner while it is
/// subscribed, and the stream follows each later open of the name.
Stream<StoreAccess> accessChangesOf(String databaseName) =>
    _nameAccessOf(databaseName).changes;

/// The changes of one database name, forwarded from the open request of that
/// name while it is pending, and the listeners counted on that request.
final class _NameAccess {
  _NameAccess() {
    _changes = StreamController<StoreAccess>.broadcast(
      onListen: () {
        _listeners++;
        _entry?.watch(1);
      },
      onCancel: () {
        _listeners--;
        _entry?.watch(-1);
      },
    );
  }

  late final StreamController<StoreAccess> _changes;
  int _listeners = 0;
  IndexedDbOpening? _entry;
  void Function()? _forward;
  IncompatibleStoreError? _superseded;
  bool _readOnly = false;
  Future<void>? _probing;

  Stream<StoreAccess> get changes => _changes.stream;

  void attach(IndexedDbOpening entry) {
    _entry = entry;
    entry.watch(_listeners);
    _forward = entry.addListener(_changes.add);
  }

  void detach() {
    _forward?.call();
    _forward = null;
    _entry = null;
  }

  Future<void> close() => _changes.close();
}

/// The refusal of [databaseName] once a newer build has upgraded it in this
/// page, or null. It is kept for good: every later call of the name is refused
/// with it, and sends no open request.
IncompatibleStoreError? supersededOf(String databaseName) =>
    _names[databaseName]?._superseded;

/// The access of [databaseName] as a backend reports it now.
StoreAccess accessOfName(String databaseName) {
  if (supersededOf(databaseName) != null) {
    return StoreAccess.supersededByNewerBuild;
  }
  final pending = pendingOpenOf(databaseName)?.access ?? StoreAccess.free;
  final readOnly = _names[databaseName]?._readOnly ?? false;
  return worseAccess(
    pending,
    readOnly ? StoreAccess.readOnlyByNewerBuild : StoreAccess.free,
  );
}

/// Records whether the mark of [databaseName] forbids this build to change it,
/// and tells each listener the access once, when that starts and when it ends.
/// Called at every mark read. Under a worse access nothing changes for a
/// listener, so nothing is told.
void setReadOnly(String databaseName, {required bool forbidden}) {
  final name = _nameAccessOf(databaseName);
  if (name._readOnly == forbidden) return;
  final before = accessOfName(databaseName);
  name._readOnly = forbidden;
  final now = accessOfName(databaseName);
  if (now != before) name._changes.add(now);
}

/// Records that a newer build holds [databaseName], refused with [error], and
/// tells each listener once. The first to learn it sets it; later ones are
/// no-ops.
void supersede(String databaseName, IncompatibleStoreError error) {
  final name = _nameAccessOf(databaseName);
  if (name._superseded != null) return;
  name._superseded = error;
  name._changes.add(StoreAccess.supersededByNewerBuild);
}

/// Whether a listener of the changes of [databaseName] is subscribed.
bool hasListenersOf(String databaseName) =>
    (_names[databaseName]?._listeners ?? 0) > 0;

/// The probe pending for [databaseName], or null when nothing is being asked.
Future<void>? probingOf(String databaseName) => _names[databaseName]?._probing;

/// Runs [probe] for [databaseName], or joins the probe already pending for it:
/// the probes of one name run one at a time.
Future<void> probeName(String databaseName, Future<void> Function() probe) {
  final name = _nameAccessOf(databaseName);
  return name._probing ??= probe().whenComplete(() => name._probing = null);
}

/// Closes the changes of every database name and forgets the registry, for
/// the tests: each test starts with no name known.
@visibleForTesting
Future<void> resetStoreAccessForTests() async {
  final names = _names.values.toList();
  _names.clear();
  _pending.clear();
  for (final name in names) {
    name.detach();
    await name.close();
  }
}
