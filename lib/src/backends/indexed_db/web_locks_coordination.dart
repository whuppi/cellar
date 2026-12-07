import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:web/web.dart' as web;

import 'package:cellar/src/decorators/chunked/chunk_coordination.dart';

/// The Web Lock name of the readers of [key] in the database [databaseName].
///
/// Names are built here and nowhere else; [databaseName] and [key] are encoded, so
/// the spaces that split a name split it one way only.
String readLockName(String databaseName, String key) =>
    'cellar r ${Uri.encodeComponent(databaseName)} ${Uri.encodeComponent(key)}';

/// The Web Lock name of the writer filling [generation] of [key] in the
/// database [databaseName].
String fillLockName(String databaseName, String key, int generation) =>
    'cellar f ${Uri.encodeComponent(databaseName)} '
    '${Uri.encodeComponent(key)} $generation';

/// The Web Lock name of the live handles of the backend object [instance] of
/// the database [databaseName]: held by that object while it has a handle, so a
/// sweep that is granted it knows the instance is gone.
String handleLockName(String databaseName, String instance) =>
    'cellar h ${Uri.encodeComponent(databaseName)} $instance';

/// Takes the exclusive lock [name] of [locks] and keeps it until the returned
/// function is called, or answers null when [ifAvailable] and the lock is
/// held. The lock is held by a promise only the release function settles; the
/// browser also releases it when the document unloads or the worker ends.
Future<void Function()?> holdLock(
  web.LockManager locks,
  String name, {
  bool ifAvailable = false,
}) {
  final granted = Completer<void Function()?>();
  final release = Completer<void>();
  final callback = ((JSAny? lock) {
    if (lock.isUndefinedOrNull) {
      granted.complete(null);
      return null;
    }
    granted.complete(() {
      if (!release.isCompleted) release.complete();
    });
    return release.future.then<JSAny?>((_) => null).toJS;
  }).toJS;
  unawaited(
    locks
        .request(
          name,
          web.LockOptions(mode: 'exclusive', ifAvailable: ifAvailable),
          callback,
        )
        .toDart
        .then<void>(
          (_) {},
          onError: (Object error, StackTrace stack) {
            if (!granted.isCompleted) granted.completeError(error, stack);
          },
        ),
  );
  return granted.future;
}

/// The lock manager of the global scope (a window or a worker), or null when
/// it has none: a page that is not a secure context, or an old browser.
web.LockManager? globalLockManager() {
  final navigator = globalContext.getProperty<JSAny?>('navigator'.toJS);
  if (navigator.isUndefinedOrNull) return null;
  final locks = (navigator! as JSObject).getProperty<JSAny?>('locks'.toJS);
  if (locks.isUndefinedOrNull) return null;
  return locks! as web.LockManager;
}

/// Coordinates the instances of one database across every window and worker
/// of the origin with Web Locks.
///
/// A reader holds a shared lock on its key's read name. A writer holds an
/// exclusive lock on the fill name of its generation. A commit that removes
/// chunk records tries an exclusive lock on the read name with `ifAvailable`:
/// it never waits, so a reader and a commit never wait for each other in a
/// cycle, and a reader that arrives while the commit holds the name waits for
/// it. A lock is held until the promise its callback returned settles, and
/// the browser releases it when the document unloads or the worker ends.
final class WebLocksCoordination implements ChunkCoordination {
  /// Coordinates the database named [_databaseName] through [_locks].
  WebLocksCoordination(this._databaseName, this._locks);

  final String _databaseName;
  final web.LockManager _locks;

  @override
  bool get acrossInstances => true;

  @override
  Future<void Function()> holdRead(String key) async =>
      (await _hold(readLockName(_databaseName, key), shared: true))!;

  @override
  Future<void Function()?> holdFill(String key, int generation) => _hold(
    fillLockName(_databaseName, key, generation),
    shared: false,
    ifAvailable: true,
  );

  /// Takes the lock [name] and keeps it until the returned function is
  /// called, or answers null when [ifAvailable] and the lock is held. The
  /// lock is held by a promise only the release function settles.
  Future<void Function()?> _hold(
    String name, {
    required bool shared,
    bool ifAvailable = false,
  }) {
    final granted = Completer<void Function()?>();
    final release = Completer<void>();
    late final Future<void> settled;
    final callback = ((JSAny? lock) {
      if (lock.isUndefinedOrNull) {
        granted.complete(null);
        return null;
      }
      granted.complete(() {
        if (release.isCompleted) return;
        release.complete();
        _releasing(name, settled);
      });
      return release.future.then<JSAny?>((_) => null).toJS;
    }).toJS;
    settled = _request(
      name,
      shared: shared,
      ifAvailable: ifAvailable,
      callback,
      (error, stack) {
        if (!granted.isCompleted) granted.completeError(error, stack);
      },
    );
    return granted.future;
  }

  @override
  Future<bool> isFilling(String key, int generation) async {
    final name = fillLockName(_databaseName, key, generation);
    await _afterOwnReleases(name);
    final held = Completer<bool>();
    final callback = ((JSAny? lock) {
      held.complete(lock.isUndefinedOrNull);
      return null;
    }).toJS;
    unawaited(
      _request(name, shared: true, ifAvailable: true, callback, (error, stack) {
        if (!held.isCompleted) held.completeError(error, stack);
      }),
    );
    return held.future;
  }

  @override
  Future<T> alone<T>(String key, Future<T> Function(bool alone) body) async {
    final name = readLockName(_databaseName, key);
    await _afterOwnReleases(name);
    final result = Completer<T>();
    late final Future<void> settled;
    // The browser calls back in the root zone: the body runs in the zone the
    // caller asked from, so what a zone guards or records still reaches it.
    final zone = Zone.current;
    final callback = ((JSAny? lock) {
      // The lock is held until this promise settles, and it settles on a
      // value and on an error alike: the body's outcome goes to [result].
      return zone
          .run(
            () => body(!lock.isUndefinedOrNull).then<JSAny?>(
              (value) {
                _releasing(name, settled);
                result.complete(value);
                return null;
              },
              onError: (Object error, StackTrace stack) {
                _releasing(name, settled);
                result.completeError(error, stack);
                return null;
              },
            ),
          )
          .toJS;
    }).toJS;
    settled = _request(name, shared: false, ifAvailable: true, callback, (
      error,
      stack,
    ) {
      if (!result.isCompleted) result.completeError(error, stack);
    });
    unawaited(settled);
    return result.future;
  }

  /// The requests of this object whose lock on a name was let go of and that
  /// the browser has not yet finished releasing.
  final Map<String, Set<Future<void>>> _letGo = {};

  /// Notes that this object let go of its lock on [name]: [settled] completes
  /// when the browser has released it.
  void _releasing(String name, Future<void> settled) {
    final letGo = _letGo.putIfAbsent(name, () => {});
    letGo.add(settled);
    unawaited(
      settled.whenComplete(() {
        letGo.remove(settled);
        if (letGo.isEmpty) _letGo.remove(name);
      }),
    );
  }

  /// Waits until the browser has released every lock on [name] that this
  /// object let go of, never one it still holds. Without it a commit that
  /// follows a read, or another commit, of this object asks while the browser
  /// still counts the lock held, and is told it is not alone.
  Future<void> _afterOwnReleases(String name) async {
    final letGo = _letGo[name];
    if (letGo != null) await Future.wait(letGo.toList());
  }

  /// Asks for the lock [name]; [callback] runs when the request is decided.
  /// A request the browser refuses outright (a sandboxed frame, a document
  /// that is gone) never reaches [callback], and [failed] hears of it. The
  /// future completes when the lock, if it was granted, has been released.
  Future<void> _request(
    String name,
    JSFunction callback,
    void Function(Object error, StackTrace stack) failed, {
    required bool shared,
    required bool ifAvailable,
  }) => _locks
      .request(
        name,
        web.LockOptions(
          mode: shared ? 'shared' : 'exclusive',
          ifAvailable: ifAvailable,
        ),
        callback,
      )
      .toDart
      .then<void>((_) {}, onError: failed);
}
