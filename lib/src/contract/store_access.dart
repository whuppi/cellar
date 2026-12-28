import 'dart:async';

/// Whether this build can use its store now. A minor version may add a value;
/// switch with a default.
enum StoreAccess {
  /// The store opens and serves calls.
  free,

  /// An older build's tab holds the database, so an open waits for that tab
  /// to let go. An open that must repair the database reports it too, while
  /// any other tab holds the database.
  heldByOlderBuild,

  /// A newer build has upgraded the database, which this build refuses. The
  /// app reloads the page to use the store again.
  supersededByNewerBuild,

  /// A newer build has said that this build must not change the store. Reads
  /// still work; every change throws an `IncompatibleStoreError` whose
  /// `readable` is true.
  readOnlyByNewerBuild,
}

/// The store access a backend reports: its current value and each change of
/// it. A backend on a store with no other opener offers no reporter
/// (`capabilities.storeAccess` is null), and a caller reads that as
/// [StoreAccess.free].
///
/// No 2.x release adds a member or a parameter here. A new ability is a new
/// capability, or a second interface that extends this one.
abstract interface class StoreAccessReporter {
  /// The access now.
  StoreAccess get access;

  /// Each change of [access], as a broadcast stream of the new values.
  Stream<StoreAccess> get changes;

  /// Opens the store when it is not open, and completes when that open ends.
  /// Fails with a `StoreHeldError` when the hold outlasts its bound, with an
  /// `IncompatibleStoreError` when the store is newer than this build, and with
  /// the disposed error when the backend is disposed first. An open that fails
  /// for any other reason completes this future: the first operation reports
  /// the failure.
  Future<void> ready();
}

/// The rank of [access] between two stores: the higher one is the worse.
int _rankOf(StoreAccess access) => switch (access) {
  StoreAccess.free => 0,
  StoreAccess.heldByOlderBuild => 1,
  StoreAccess.readOnlyByNewerBuild => 2,
  StoreAccess.supersededByNewerBuild => 3,
};

/// The worse of [a] and [b]: superseded is worse than read-only, read-only than
/// held, held than free. On a tie the first one is answered.
StoreAccess worseAccess(StoreAccess a, StoreAccess b) =>
    _rankOf(a) >= _rankOf(b) ? a : b;

/// The reporter of a layer over two stores: the worse of [first] and [second],
/// where a null one reports free. Null when neither store reports.
StoreAccessReporter? worseStoreAccess(
  StoreAccessReporter? first,
  StoreAccessReporter? second,
) {
  if (first == null && second == null) return null;
  return _WorseStoreAccess(first, second);
}

/// [worseStoreAccess]. Its changes are one event per change of the worse value,
/// subscribed to the two stores only while it has a listener.
final class _WorseStoreAccess implements StoreAccessReporter {
  _WorseStoreAccess(this._first, this._second) {
    _changes = StreamController<StoreAccess>.broadcast(
      onListen: _listen,
      onCancel: _unlisten,
    );
  }

  final StoreAccessReporter? _first;
  final StoreAccessReporter? _second;
  late final StreamController<StoreAccess> _changes;
  final List<StreamSubscription<StoreAccess>> _subscriptions = [];
  StoreAccess _last = StoreAccess.free;
  StoreAccess _firstSeen = StoreAccess.free;
  StoreAccess _secondSeen = StoreAccess.free;

  @override
  StoreAccess get access => worseAccess(
    _first?.access ?? StoreAccess.free,
    _second?.access ?? StoreAccess.free,
  );

  @override
  Stream<StoreAccess> get changes => _changes.stream;

  @override
  Future<void> ready() => Future.wait<void>([
    _first?.ready() ?? Future<void>.value(),
    _second?.ready() ?? Future<void>.value(),
  ]).then<void>((_) {});

  void _listen() {
    _firstSeen = _first?.access ?? StoreAccess.free;
    _secondSeen = _second?.access ?? StoreAccess.free;
    _last = worseAccess(_firstSeen, _secondSeen);
    final first = _first;
    if (first != null) {
      _subscriptions.add(
        first.changes.listen((value) {
          _firstSeen = value;
          _emit();
        }),
      );
    }
    final second = _second;
    if (second != null) {
      _subscriptions.add(
        second.changes.listen((value) {
          _secondSeen = value;
          _emit();
        }),
      );
    }
  }

  void _unlisten() {
    for (final subscription in _subscriptions) {
      unawaited(subscription.cancel());
    }
    _subscriptions.clear();
  }

  /// Judges each change by the value its store reported, not by a read at
  /// delivery, since several changes may be delivered after they all happened.
  void _emit() {
    final next = worseAccess(_firstSeen, _secondSeen);
    if (next == _last) return;
    _last = next;
    _changes.add(next);
  }
}
