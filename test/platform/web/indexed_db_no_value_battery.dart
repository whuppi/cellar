/// A row the browser gives no value for is a failed read, not a damaged
/// object: the row is there, and the next read may answer it. Invoked ONLY by
/// the web suite.
library;

import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/src/backends/indexed_db/format/old_objects_engine.dart'
    show debugBeforeDrain;
import 'package:test/test.dart';

import '../../harness/timeouts.dart';
import 'indexed_db_helpers.dart';

var _databases = 0;

/// Replaces [method] of the browser's object stores until the test ends. The
/// JavaScript [body] sees `original`, `this` and the call's `arguments`.
void _patchStore(String method, String body) {
  final store = globalContext
      .getProperty<JSObject>('IDBObjectStore'.toJS)
      .getProperty<JSObject>('prototype'.toJS);
  final original = store.getProperty<JSFunction>(method.toJS);
  final factory = globalContext
      .getProperty<JSFunction>('Function'.toJS)
      .callAsConstructor<JSFunction>(
        'original'.toJS,
        'let calls = 0; return function () { $body };'.toJS,
      );
  store.setProperty(method.toJS, factory.callAsFunction(null, original));
  addTearDown(() => store.setProperty(method.toJS, original));
}

/// The first `getAll` of the parts answers null in place of its first value.
void _noValueOnce() => _patchStore('getAll', '''
  const request = original.apply(this, arguments);
  if (this.name !== 'parts' || calls++ > 0) return request;
  const own = Object.getOwnPropertyDescriptor(IDBRequest.prototype, 'result');
  Object.defineProperty(request, 'result', { get() {
    const values = own.get.call(request).slice();
    values[0] = null;
    return values;
  } });
  return request;''');

/// Every `count` of a row of the parts answers 0.
void _countsNone() => _patchStore('count', '''
  return this.name === 'parts'
      ? original.call(this, ['no such key'])
      : original.apply(this, arguments);''');

/// The first `get` of a part answers nothing.
void _noPartOnce() => _patchStore('get', '''
  return this.name === 'parts' && calls++ === 0
      ? original.call(this, ['no such key'])
      : original.apply(this, arguments);''');

/// Every `get` of the 1.0.0 row [recordKey] fails as Chrome fails the read of
/// a large value whose file is gone.
void _getFails(String recordKey) => _patchStore('get', '''
  if (this.name !== 'files' || arguments[0] !== '$recordKey') {
    return original.apply(this, arguments);
  }
  const request = {
    error: new DOMException('the value is gone', 'NotReadableError'),
  };
  Promise.resolve().then(() => request.onerror(new Event('error')));
  return request;''');

Matcher _readError(String cause) =>
    isA<ReadError>().having((e) => '${e.cause}', 'cause', contains(cause));

Matcher _corrupted(String cause) => isA<CorruptedObjectError>().having(
  (e) => '${e.cause}',
  'cause',
  contains(cause),
);

const _noValue = 'the browser returned no value for a stored row';

void runIndexedDbNoValueBattery() {
  group('IndexedDbBackend row without a value', () {
    final body = Uint8List.fromList([for (var i = 0; i < 40000; i++) i & 0xff]);
    late String name;
    late IndexedDbBackend backend;

    setUp(() {
      name = 'cellar_no_value_${_databases++}';
      backend = IndexedDbBackend(databaseName: name);
      addTearDown(backend.dispose);
    });

    final reads = <String, Future<Object?> Function()>{
      'read': () => backend.read('k'),
      'readRange': () => backend.readRange('k', start: 0, length: 10),
      'readStream': () => backend.readStream('k').toList(),
      'copy': () => backend.copy('k', 'l'),
    };
    for (final MapEntry(key: label, value: run) in reads.entries) {
      test('$label of an object whose part answers no value is a ReadError, '
          'and the next one is whole', () async {
        await backend.write('k', body);
        _noValueOnce();

        await expectLater(run(), throwsA(_readError(_noValue)));

        await run();
        expect(await backend.read('k'), body);
      }, timeout: t(10));
    }

    test('a part that answers no value and counts as absent is the missing '
        'part', () async {
      await backend.write('k', body);
      _noValueOnce();
      _countsNone();

      await expectLater(
        backend.read('k'),
        throwsA(_corrupted('missing part of generation')),
      );
    }, timeout: t(10));

    test(
      'a part that is neither bytes nor a Blob is a damaged object',
      () async {
        await backend.write('k', body);
        final [row] = await rawPartRows(name);
        await rawPut(
          name,
          'parts',
          <JSAny>['k'.toJS, (row[1]! as String).toJS, 0.toJS].toJS,
          'text'.toJS,
        );

        await expectLater(
          backend.read('k'),
          throwsA(_corrupted('part 0 is neither bytes nor a Blob')),
        );
      },
      timeout: t(10),
    );

    group('of an old object', () {
      setUp(() async {
        // The drain waits until the test ends: the object is still old.
        final drainGo = Completer<void>();
        debugBeforeDrain = () => drainGo.future;
        addTearDown(() {
          debugBeforeDrain = null;
          drainGo.complete();
        });
        await makeOldStore(name);
        await plantOldChunkedObject(name, 'k', body);
      });

      test('a move whose read-back gets no value is a ReadError, and the next '
          'move lands', () async {
        _noPartOnce();

        await expectLater(
          backend.replaceMetadata('k', metadata: {'a': '1'}),
          throwsA(_readError(_noValue)),
        );
        expect(await rawObjectKeys(name), isEmpty);

        await backend.replaceMetadata('k', metadata: {'a': '1'});
        expect(await backend.read('k'), body);
      }, timeout: t(10));

      test('a move whose read-back counts the part as absent is a damaged '
          'object', () async {
        _noPartOnce();
        _patchStore('count', '''
          return this.name === 'parts' && !(arguments[0] instanceof IDBKeyRange)
              ? original.call(this, ['no such key'])
              : original.apply(this, arguments);''');

        await expectLater(
          backend.replaceMetadata('k', metadata: {'a': '1'}),
          throwsA(_corrupted('part 0 missing after the move')),
        );
        expect(await backend.read('k'), body);
      }, timeout: t(10));

      for (final (label, row) in [
        ('chunk', 'k__g0__c0'),
        ('manifest', 'k__manifest'),
      ]) {
        test('a $label the browser fails to read is a ReadError with the '
            "browser's name for it", () async {
          _getFails(row);

          await expectLater(
            backend.read('k'),
            throwsA(
              isA<ReadError>()
                  .having((e) => e.key, 'key', isNotEmpty)
                  .having(
                    (e) => '${e.cause}',
                    'cause',
                    'NotReadableError: the value is gone',
                  ),
            ),
          );
        }, timeout: t(10));
      }
    });
  });
}
