/// Every IndexedDB database of the web suite ends with the test that opened it.
///
/// A browser gives an origin a share of the disk, and a phone's share is small:
/// a suite that keeps its databases to its end fills it. The web suite calls
/// [endDatabasesWithTheirTest] before it registers a battery. A battery gets a
/// store with `endsWithTest`, or disposes the one it made.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:test/test.dart';
import 'package:web/web.dart' as web;

import '../../../tool/compat/web/idb_io.dart'
    show allDatabases, databaseExists, listsDatabases;
import '../../harness/step_log.dart';

/// Wraps `IDBFactory.open`, `IDBFactory.deleteDatabase` and
/// `IDBDatabase.close`, and answers what they saw. Each wrapper calls the
/// browser's own function with the same `this` and arguments.
///
/// A page alone is watched: what a worker or a frame opens is not seen here, and
/// the check at the end of the run finds it where the browser can list.
const _watcher = r'''
const left = new Set(), connections = new Map(), ids = new WeakMap();
let opened = new Set();
let next = 0;
const factory = IDBFactory.prototype, database = IDBDatabase.prototype;
const open = factory.open, remove = factory.deleteDatabase, close = database.close;
factory.open = function (name) {
  const request = open.apply(this, arguments);
  left.add(String(name));
  opened.add(String(name));
  request.addEventListener('success', () => {
    const id = next++;
    ids.set(request.result, id);
    connections.set(id, String(name));
    request.result.addEventListener('close', () => connections.delete(id));
  });
  return request;
};
factory.deleteDatabase = function (name) {
  const request = remove.apply(this, arguments);
  request.addEventListener('success', () => left.delete(String(name)));
  return request;
};
database.close = function () {
  connections.delete(ids.get(this));
  return close.call(this);
};
return () => {
  const seen = {
    opened: [...opened].filter((name) => left.has(name)),
    open: [...connections.values()],
    left: [...left],
  };
  opened = new Set();
  connections.clear();
  return JSON.stringify(seen);
};
''';

/// What the page did since the last look: the databases it opened and did not
/// delete, and those it holds a connection to. Beside them, every database of
/// the run that it opened and did not delete.
typedef _Seen = ({List<String> opened, List<String> open, List<String> left});

/// Watches the databases this page opens, and at the end of each test, after
/// the test's own tear-downs:
///
/// - fails the test that leaves a connection open, naming its database;
/// - deletes the databases, and fails the test when a delete does not end, which
///   is a connection the page does not know of.
///
/// At the end of the run no database may be left. A browser that can list its
/// databases is asked; for one that cannot, each name the page opened and did
/// not see deleted is looked up. Prints how much the origin still stores.
void endDatabasesWithTheirTest() {
  final watch =
      globalContext
              .getProperty<JSFunction>('Function'.toJS)
              .callAsConstructor<JSFunction>(_watcher.toJS)
              .callAsFunction()!
          as JSFunction;
  _Seen seen() {
    final json = (watch.callAsFunction()! as JSString).toDart;
    final names = (jsonDecode(json) as Map).cast<String, List<Object?>>();
    return (
      opened: names['opened']!.cast(),
      open: names['open']!.cast(),
      left: names['left']!.cast(),
    );
  }

  // The first tear-down of the root group runs after every other of a test:
  // those of its groups, and those it registered itself.
  tearDown(() async {
    final (:opened, :open, left: _) = seen();
    for (final name in opened) {
      await _delete(name);
    }
    expect(
      open,
      isEmpty,
      reason:
          'databases whose connection the test leaves open: dispose the '
          'store, or close the database, before the test ends',
    );
  });

  tearDownAll(() async {
    final lists = listsDatabases;
    final names = lists
        ? await allDatabases().boundedStep(
            const Duration(seconds: 5),
            'the browser lists its databases, which a blocked delete holds up',
          )
        : [
            for (final name in seen().left)
              if (await databaseExists(name)) name,
          ];
    print(
      'databases at the end of the run: ${names.length} '
      '(${lists ? 'listed by the browser' : 'each name looked up: this browser lists none'}), '
      'and the origin stores ${await _stored()}',
    );
    expect(names, isEmpty, reason: 'databases the suite leaves behind');
  });
}

/// How much the origin stores, and how much it may. Safari 15.4 has
/// `navigator.storage` and no `estimate`.
Future<String> _stored() async {
  final storage = web.window.navigator.storage;
  if (!(storage as JSObject).has('estimate')) {
    return 'an amount that this browser does not tell';
  }
  final estimate = await storage.estimate().toDart;
  return '${(estimate.usage / 1e6).round()} of '
      '${(estimate.quota / 1e6).round()} MB';
}

/// Deletes the database [name].
///
/// A `blocked` event is no leak and fails nothing. Measured in Chrome: a delete
/// asked for right after a close is blocked at first, while the closed
/// connection ends a transaction, and goes through about a millisecond later.
/// Those transactions were all read-only. A delete that an open connection holds
/// does not end, and that is what fails the test.
Future<void> _delete(String name) {
  final done = Completer<void>();
  final request = web.window.indexedDB.deleteDatabase(name);
  request.onsuccess = ((web.Event _) => done.complete()).toJS;
  request.onerror = ((web.Event _) {
    done.completeError(StateError('the delete of the database $name failed'));
  }).toJS;
  return done.future.boundedStep(
    const Duration(seconds: 5),
    'the delete of the database $name, which an open connection holds',
  );
}
