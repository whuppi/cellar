import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:cellar/src/contract/key_locks.dart';
import 'package:web/web.dart' as web;

/// The Web Lock name of the live handles of the backend object [instance] of
/// the database [databaseName]: held by that object while it has a handle, so
/// a sweep that is granted it knows the instance is gone.
String handleLockName(String databaseName, String instance) =>
    'cellar h ${Uri.encodeComponent(databaseName)} $instance';

/// The Web Lock name of the generation [lease] of the database
/// [databaseName]: a reader or a handle holds it shared, a writer holds it
/// exclusive while it fills, and the sweep takes it exclusive with
/// `ifAvailable` to delete the generation's parts.
String generationLockName(String databaseName, String lease) =>
    'cellar-gen:${Uri.encodeComponent(databaseName)}:$lease';

/// The Web Lock name of the copy that fills the database [database] (the
/// tombstone's name) of the bucket database [databaseName]: held by the copy
/// while it runs, so a sweep that is granted it knows the copy is dead.
String copyLockName(String databaseName, String database) =>
    'cellar c ${Uri.encodeComponent(databaseName)} '
    '${Uri.encodeComponent(database)}';

/// The Web Lock that a tab whose open of [databaseName] was blocked holds until
/// its request ends. A request queued behind it asks for this lock to learn
/// that an older tab holds the database.
String heldLockName(String databaseName) =>
    'cellar held ${Uri.encodeComponent(databaseName)}';

/// The longest a key lock's take waits. It equals the filesystem's default
/// lock wait.
const Duration keyLockWait = Duration(seconds: 30);

/// The Web Lock name of the hold of [key] in [space] of the database
/// [databaseName]. The key is encoded, so no key can read as another name.
String keyLockName(String databaseName, KeyLockSpace space, String key) =>
    'cellar k ${Uri.encodeComponent(databaseName)} ${space.name} '
    '${Uri.encodeComponent(key)}';

/// Takes the lock [name] of [locks], shared or exclusive, and keeps it until
/// the function it answers is called, or answers null when [ifAvailable] and
/// the lock is held. The spec refuses a [signal] with [ifAvailable], so a
/// caller passes one only when it waits. An abort of [signal] while the request waits makes the
/// returned future fail and grants nothing; once the lock is granted the abort
/// has no effect. Calling that function ends the hold and returns the request's
/// own promise, which settles only once the browser has released the lock: the
/// spec queues the release on the lock task queue when the callback's promise
/// settles, and the request's promise settles after it. A caller that awaits
/// the returned future therefore finds the lock free. The browser also releases
/// it when the document unloads or the worker ends.
Future<Future<void> Function()?> holdLock(
  web.LockManager locks,
  String name, {
  bool ifAvailable = false,
  bool shared = false,
  web.AbortSignal? signal,
}) {
  final granted = Completer<Future<void> Function()?>();
  final release = Completer<void>();
  late final Future<void> requested;
  final callback = ((JSAny? lock) {
    if (lock.isUndefinedOrNull) {
      granted.complete(null);
      return null;
    }
    if (granted.isCompleted) {
      // The caller has already failed on this request, so nobody will release
      // a grant it hands out: it ends here, at once.
      return null;
    }
    granted.complete(() {
      if (!release.isCompleted) release.complete();
      return requested;
    });
    return release.future.then<JSAny?>((_) => null).toJS;
  }).toJS;
  final mode = shared ? 'shared' : 'exclusive';
  final request = signal == null
      ? locks.request(
          name,
          web.LockOptions(mode: mode, ifAvailable: ifAvailable),
          callback,
        )
      : locks.request(
          name,
          web.LockOptions(mode: mode, signal: signal),
          callback,
        );
  requested = request.toDart.then<void>(
    (_) {},
    onError: (Object error, StackTrace stack) {
      if (!granted.isCompleted) granted.completeError(error, stack);
    },
  );
  unawaited(requested);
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
