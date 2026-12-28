/// A read on a page with no Web Locks, while another instance deletes the object
/// and writes a new one: the bytes are of the object that was read, or the read
/// is an error. It runs over the browser as it is and over [repointBlobs], the
/// fault of a browser that reads a stored Blob by the name of its file.
library;

import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:test/test.dart';

import '../../harness/bytes_by.dart';
import '../../harness/timeouts.dart';
import 'indexed_db_helpers.dart';
import 'repointed_blobs.dart';

const int _part = 4 * 1024 * 1024;

/// Three parts, no two bytes near each other alike.
final Uint8List _old = bytesBy(3 * _part, (i) => i % 251);

final Uint8List _next = Uint8List(3 * _part)..fillRange(0, 3 * _part, 0xFF);

var _databases = 0;

/// Makes `navigator.locks` undefined with an own property, as a page that is not
/// a secure context has it, until the end of the test.
void _withoutLocks() {
  final navigator = globalContext.getProperty<JSObject>('navigator'.toJS);
  globalContext.getProperty<JSObject>('Object'.toJS).callMethodVarArgs(
    'defineProperty'.toJS,
    [
      navigator,
      'locks'.toJS,
      JSObject()
        ..setProperty('value'.toJS, globalContext.getProperty('undefined'.toJS))
        ..setProperty('configurable'.toJS, true.toJS),
    ],
  );
  addTearDown(
    () => globalContext.getProperty<JSObject>('Reflect'.toJS).callMethodVarArgs(
      'deleteProperty'.toJS,
      [navigator, 'locks'.toJS],
    ),
  );
}

/// Where the first byte of [bytes] is that the old object has not there, or null.
int? _foreignFrom(List<int> bytes, [int start = 0]) {
  for (var i = 0; i < bytes.length; i++) {
    if (bytes[i] != _old[start + i]) return start + i;
  }
  return null;
}

/// Runs the tests.
void runIndexedDbRepointedBlobsBattery() {
  final calls = <String, Future<List<int>> Function(StorageBackend, List<int>)>{
    'readStream': (reader, got) async {
      await for (final piece in reader.readStream('k')) {
        got.addAll(piece);
      }
      return got;
    },
    'read': (reader, _) => reader.read('k'),
    'readRange': (reader, _) =>
        reader.readRange('k', start: 0, length: _old.length),
    'copy': (reader, _) async {
      await reader.copy('k', 'copied');
      return reader.read('copied');
    },
  };

  group(
    'a page with no Web Locks, the object replaced under a read of it:',
    () {
      for (final repointed in [true, false]) {
        final over = repointed
            ? 'a browser that reads a Blob by its file name'
            : 'this browser';
        for (final MapEntry(key: name, value: call) in calls.entries) {
          for (final atRead in [1, 2, 3]) {
            if (!repointed && atRead > 1) continue;
            test(
              '$name gives no byte of another object, $over'
              '${repointed ? ', before its read of part $atRead' : ''}',
              () async {
                _withoutLocks();
                final database = 'cellar_repointed_${_databases++}';
                final reader = IndexedDbBackend(databaseName: database);
                final other = IndexedDbBackend(databaseName: database);
                addTearDown(reader.dispose);
                addTearDown(other.dispose);
                Future<void> replace() async {
                  await other.delete('k');
                  await other.write('another', _next);
                }

                var replaced = false;
                Future<void>? replacing;
                final restore = repointed
                    ? repointBlobs(
                        beforeRead: (read) async {
                          if (read != atRead || replaced) return;
                          replaced = true;
                          await replace();
                        },
                      )
                    : () {};
                addTearDown(restore);
                await reader.write('k', _old);

                final got = <int>[];
                Object? error;
                List<int> answer = got;
                try {
                  final running = call(reader, got);
                  if (!repointed) replacing = replace();
                  answer = await running;
                } on StorageError catch (caught) {
                  error = caught;
                }
                await replacing;
                expect(_foreignFrom(answer), isNull);
                if (repointed) {
                  expect(replaced, isTrue);
                  expect(
                    error,
                    isA<ReadError>()
                        .having((e) => e.key, 'key', 'k')
                        .having(
                          (e) => e.cause,
                          'cause',
                          'the object changed while it was read',
                        ),
                  );
                } else if (error != null) {
                  expect(
                    error,
                    anyOf(isA<ReadError>(), isA<ObjectNotFoundError>()),
                  );
                }
                restore();
                if (error == null) {
                  expect(answer, hasLength(_old.length));
                } else {
                  expect(await other.exists('copied'), isFalse);
                }
                if (!repointed) return;
                expect(await reader.read('another'), orderedEquals(_next));
                expect(
                  [
                    for (final [key, _, _] in await rawPartRows(database))
                      if (key != 'another') key,
                  ],
                  isEmpty,
                  reason: 'a part of the cut call stays',
                );
              },
              timeout: t(60),
            );
          }
        }
      }
    },
  );

  // The look at a part's row is for a page with no Web Locks alone. With them
  // the lease keeps the rows, and a read asks the database for nothing more.
  for (final locks in [true, false]) {
    test('what a read of three parts asks the database for, '
        '${locks ? 'with' : 'without'} Web Locks', () async {
      if (!locks) _withoutLocks();
      final database = 'cellar_repointed_${_databases++}';
      final backend = IndexedDbBackend(databaseName: database);
      addTearDown(backend.dispose);
      await backend.write('k', _old);
      await backend.read('k');
      final asked = <String, Map<String, int>>{};
      for (final MapEntry(key: name, value: call) in calls.entries) {
        if (name == 'copy') continue;
        final counter = _countReads();
        try {
          await call(backend, []);
        } finally {
          asked[name] = counter();
        }
      }
      for (final name in ['readStream', 'read', 'readRange']) {
        expect(asked[name], {
          'objects.get': 3,
          'parts.getAll': 1,
          'parts.getAllKeys': 1,
          if (!locks) 'parts.count': 3,
        }, reason: name);
      }
    }, timeout: t(60));
  }
}

/// Counts the reads of the object stores by store and method, until the answer
/// is called.
Map<String, int> Function() _countReads() {
  final counts = <String, int>{};
  final restore =
      globalContext
              .callMethod<JSFunction>(
                'eval'.toJS,
                r'''
(function (seen) {
  const store = IDBObjectStore.prototype, was = {};
  for (const name of ['get', 'getAll', 'getKey', 'getAllKeys', 'count', 'openCursor', 'openKeyCursor']) {
    was[name] = store[name];
    store[name] = function () { seen(this.name + '.' + name); return was[name].apply(this, arguments); };
  }
  return () => { Object.assign(store, was); };
})
'''
                    .toJS,
              )
              .callAsFunction(
                null,
                ((JSString read) {
                  counts.update(read.toDart, (n) => n + 1, ifAbsent: () => 1);
                }).toJS,
              )!
          as JSFunction;
  return () {
    restore.callAsFunction();
    return counts;
  };
}
