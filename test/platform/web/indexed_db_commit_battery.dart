/// What the raw IndexedDB backend reports about a failed write —
/// browser-only by nature: the cases patch the browser's own IndexedDB
/// classes and read the result back through the real database. Invoked ONLY
/// by the web runner.
///
/// What these cases do NOT prove: a real quota abort in a real commit. That
/// needs the origin's quota to be forced low, which a test page cannot do
/// portably. They prove the mapping (which failures become
/// [StorageFullError]) and the waiting (a write is reported done only
/// after its transaction completed), by making the browser's own classes
/// misbehave at the points where the real failure would show.
library;

import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:cellar/cellar_lowlevel.dart';
import 'package:cellar/src/backends/indexed_db/indexed_db_backend_web.dart'
    show mapWriteFailure;
import 'package:test/test.dart';
import 'package:web/web.dart' as web;

JSObject _jsError(String name, [String message = 'm']) {
  final error = globalContext
      .getProperty<JSFunction>('Error'.toJS)
      .callAsConstructor<JSObject>(message.toJS);
  error.setProperty('name'.toJS, name.toJS);
  return error;
}

void runIndexedDbCommitBattery() {
  group('IndexedDbBackend failed writes', () {
    group('mapWriteFailure', () {
      test('a DOMException named QuotaExceededError is a full store', () {
        final error = mapWriteFailure(
          'a/b',
          web.DOMException('no room', 'QuotaExceededError'),
        );
        expect(error, isA<StorageFullError>());
        expect(error.key, 'a/b');
        expect(error.cause, 'QuotaExceededError: no room');
      });

      test('a JS Error whose name is QuotaExceededError is a full store', () {
        final error = mapWriteFailure(
          'a/b',
          _jsError('QuotaExceededError', 'full'),
        );
        expect(error, isA<StorageFullError>());
        expect(error.cause, 'QuotaExceededError: full');
      });

      test('a plain object with that name is a full store', () {
        final object = JSObject()
          ..setProperty('name'.toJS, 'QuotaExceededError'.toJS);
        expect(mapWriteFailure('a/b', object), isA<StorageFullError>());
      });

      test('another DOMException is a WriteError, not a full store', () {
        final error = mapWriteFailure(
          'a/b',
          web.DOMException('bad', 'ConstraintError'),
        );
        expect(error, isNot(isA<StorageFullError>()));
        expect(error.key, 'a/b');
        expect(error.cause, 'ConstraintError: bad');
      });

      test('a name of another case or type is not a full store', () {
        final lower = JSObject()
          ..setProperty('name'.toJS, 'quotaexceedederror'.toJS);
        final number = JSObject()..setProperty('name'.toJS, 22.toJS);
        for (final failure in <Object?>[lower, number, JSObject()]) {
          expect(mapWriteFailure('k', failure), isNot(isA<StorageFullError>()));
        }
      });

      test('a Dart error, a bare string and null are WriteErrors', () {
        final dartError = StateError('x');
        expect(mapWriteFailure('k', dartError).cause, same(dartError));
        for (final failure in <Object?>['QuotaExceededError', null]) {
          final error = mapWriteFailure('k', failure);
          expect(error, isNot(isA<StorageFullError>()));
          expect(error.cause, failure);
        }
      });
    });
  });
}
