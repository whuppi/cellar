// Web variants of the A9 group 7 laws (test/platform/native/plaintext_handles_battery.dart):
// a decrypted handle belongs to the instance that made it, and the layer
// leaves no object or key of its own. Each instance is an EncryptedBackend
// over its own IndexedDbBackend objects on the same database names, as two
// tabs or two cellars do. A handle is a Blob URL of a file of the origin's
// private file system, and its bytes are read back with fetch().
//
// Law 2 has no in-page form: an owner that died cannot be killed inside one
// page. The web form plants a handle folder whose owner holds no lock, which
// is the state the sweep judges.

import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/src/backends/indexed_db/indexed_db_backend_web.dart'
    as web_backend
    show
        IndexedDbBackend,
        indexedDbBackendCanCreateWritable,
        indexedDbBackendWithSeams;
import 'package:cellar/src/foundation/clock.dart';
import 'package:cellar/src/rules/key_validation.dart' as keys;
import 'package:cellar/src/testing/kit/list_all.dart';
import 'package:test/test.dart';
import 'package:web/web.dart' as web;

import '../../harness/fake_encryptor.dart';

/// The bytes a handle's Blob URL serves.
Future<Uint8List> _bytesAt(MaterializedObject handle) async {
  final url = (handle as MaterializedUri).uri.toString();
  final response = await web.window.fetch(url.toJS).toDart;
  return (await response.arrayBuffer().toDart).toDart.asUint8List();
}

/// The names of [dir]'s entries.
Future<List<String>> _namesIn(web.FileSystemDirectoryHandle dir) async {
  final names = <String>[];
  final entries = dir.callMethod<JSObject>('keys'.toJS);
  while (true) {
    final step = await entries
        .callMethod<JSPromise<JSObject>>('next'.toJS)
        .toDart;
    if (step.getProperty<JSBoolean>('done'.toJS).toDart) break;
    names.add(step.getProperty<JSString>('value'.toJS).toDart);
  }
  return names;
}

/// The files under [dir], as paths from it. A missing folder has none.
Future<List<String>> _filesUnder(
  web.FileSystemDirectoryHandle dir, [
  String prefix = '',
]) async {
  final files = <String>[];
  for (final name in await _namesIn(dir)) {
    try {
      await dir.getFileHandle(name).toDart;
      files.add('$prefix$name');
    } catch (_) {
      final folder = await dir.getDirectoryHandle(name).toDart;
      files.addAll(await _filesUnder(folder, '$prefix$name/'));
    }
  }
  return files;
}

/// The files of the handle folder of [databaseName] in the origin's private
/// file system.
Future<List<String>> _handleFiles(String databaseName) async {
  final web.FileSystemDirectoryHandle database;
  try {
    final root = await web.window.navigator.storage.getDirectory().toDart;
    final handles = await root.getDirectoryHandle('cellar-handles').toDart;
    database = await handles
        .getDirectoryHandle('d-${Uri.encodeComponent(databaseName)}')
        .toDart;
  } catch (error, stack) {
    final name = (error as JSObject).getProperty<JSString?>('name'.toJS);
    if (name?.toDart == 'NotFoundError') return const [];
    Error.throwWithStackTrace(error, stack);
  }
  return _filesUnder(database);
}

/// One instance of the layer: its own backends over the given database names.
final class _Layer {
  _Layer(String name, {Clock? clock, void Function(String message)? onNotice})
    : plainName = '$name-plain',
      inner = web_backend.indexedDbBackendWithSeams(
        databaseName: name,
        clock: clock,
      ),
      plain = web_backend.indexedDbBackendWithSeams(
        databaseName: '$name-plain',
        clock: clock,
        onNotice: onNotice,
      );

  /// The database name of the plaintext store.
  final String plainName;
  final web_backend.IndexedDbBackend inner;
  final web_backend.IndexedDbBackend plain;

  late final EncryptedBackend layer = EncryptedBackend(
    inner: inner,
    encryptor: FakeEncryptor(),
    keyResolver: const FixedKeyResolver('web-key'),
    plaintextMaterializer: plain,
  );
}

Uint8List _text(String s) => Uint8List.fromList(s.codeUnits);

/// The calls a handle's file makes in the origin's private file system, by the
/// class that has them.
const _fileCalls = {
  'StorageManager': ['getDirectory'],
  'FileSystemDirectoryHandle': [
    'getDirectoryHandle',
    'getFileHandle',
    'removeEntry',
  ],
  'FileSystemFileHandle': ['createWritable', 'getFile'],
  'FileSystemWritableFileStream': ['write', 'close', 'abort'],
};

/// The page's private file system, whose calls are counted and one of which is
/// refused. No fake of that file system exists, so the browser's own methods are
/// wrapped, and put back by [restore].
final class _RefusingFiles {
  _RefusingFiles() {
    final wrap = globalContext
        .getProperty<JSFunction>('Function'.toJS)
        .callAsConstructor<JSFunction>(
          'state'.toJS,
          'name'.toJS,
          'original'.toJS,
          'return function () {'
                  ' state.calls++;'
                  ' if (state.calls === state.at) {'
                  ' state.refused = name;'
                  ' return Promise.reject(new DOMException("simulated", state.error)); }'
                  ' return original.apply(this, arguments); };'
              .toJS,
        );
    for (final MapEntry(key: type, value: methods) in _fileCalls.entries) {
      final proto = globalContext
          .getProperty<JSObject>(type.toJS)
          .getProperty<JSObject>('prototype'.toJS);
      for (final method in methods) {
        final original = proto.getProperty<JSFunction>(method.toJS);
        _originals.add((proto, method, original));
        proto.setProperty(
          method.toJS,
          wrap.callAsFunction(null, _state, method.toJS, original),
        );
      }
    }
  }

  final JSObject _state =
      {'calls': 0, 'at': 0, 'error': ''}.jsify()! as JSObject;
  final List<(JSObject, String, JSFunction)> _originals = [];

  int get calls => _state.getProperty<JSNumber>('calls'.toJS).toDartInt;

  /// The method that was refused, or null when none was.
  String? get refused => _state.getProperty<JSString?>('refused'.toJS)?.toDart;

  /// Refuses the [n]-th call from now with a `DOMException` named [error].
  void refuseCall(int n, String error) {
    _state
      ..setProperty('at'.toJS, (calls + n).toJS)
      ..setProperty('error'.toJS, error.toJS)
      ..setProperty('refused'.toJS, null);
  }

  void restore() {
    for (final (proto, method, original) in _originals) {
      proto.setProperty(method.toJS, original);
    }
  }
}

/// A clock the test moves by hand: a sweep that reads its age sees the year
/// the test sets.
final class _MovableClock implements Clock {
  _MovableClock(this.wall);

  DateTime wall;

  @override
  DateTime now() => wall;

  @override
  Duration monotonic() => Duration.zero;
}

/// A database name no other test of this run uses.
String _name(String law) =>
    'cellar_plain_${law}_${DateTime.now().microsecondsSinceEpoch}';

void runIndexedDbPlaintextHandlesBattery() {
  group(
    'A9 group 7 on the web: a decrypted handle belongs to its instance',
    () {
      test("a second instance's first materialize leaves the first instance's "
          'handles readable', () async {
        final name = _name('law1');
        final a = _Layer(name);
        addTearDown(a.inner.dispose);
        addTearDown(a.plain.dispose);
        await a.layer.write('k', _text('plain bytes'));
        final shared = await a.layer.materialize('k');
        final privateCopy = await a.layer.materialize('k', privateCopy: true);

        final b = _Layer(name);
        addTearDown(b.inner.dispose);
        addTearDown(b.plain.dispose);
        final bHandle = await b.layer.materialize('k');
        expect(await _bytesAt(shared), _text('plain bytes'));
        expect(await _bytesAt(privateCopy), _text('plain bytes'));

        await bHandle.dispose();
        await shared.dispose();
        await privateCopy.dispose();
      });

      test(
        'a handle folder whose owner holds no lock goes at the next sweep',
        () async {
          final name = _name('law2');
          final notices = <String>[];
          final a = _Layer(name, onNotice: notices.add);
          addTearDown(a.inner.dispose);
          addTearDown(a.plain.dispose);
          await a.layer.write('k', _text('plain bytes'));
          final held = await a.layer.materialize('k', privateCopy: true);
          addTearDown(held.dispose);
          if (!web_backend.indexedDbBackendCanCreateWritable()) {
            expect(held, isA<MaterializedUri>());
            expect(held.uri.scheme, 'blob');
            expect(held.isSnapshot, isTrue);
            expect(await _bytesAt(held), _text('plain bytes'));
            expect(notices, hasLength(1));
            return;
          }
          expect(
            await _handleFiles(a.plainName),
            isNotEmpty,
            reason: 'premise',
          );

          // A folder of an owner that holds no handle lock, as a dead process
          // leaves it.
          final root = await web.window.navigator.storage.getDirectory().toDart;
          final handles = await root
              .getDirectoryHandle(
                'cellar-handles',
                web.FileSystemGetDirectoryOptions(create: true),
              )
              .toDart;
          final database = await handles
              .getDirectoryHandle(
                'd-${Uri.encodeComponent(a.plainName)}',
                web.FileSystemGetDirectoryOptions(create: true),
              )
              .toDart;
          final owner = await database
              .getDirectoryHandle(
                '0123456789abcdef',
                web.FileSystemGetDirectoryOptions(create: true),
              )
              .toDart;
          final slot = await owner
              .getDirectoryHandle(
                '0',
                web.FileSystemGetDirectoryOptions(create: true),
              )
              .toDart;
          await slot
              .getFileHandle('dead', web.FileSystemGetFileOptions(create: true))
              .toDart;

          final sweeper = _Layer(name);
          addTearDown(sweeper.plain.dispose);
          await sweeper.plain.capabilities.leftovers!.sweep();
          final files = await _handleFiles(a.plainName);
          expect(
            files.where((f) => f.startsWith('0123456789abcdef/')),
            isEmpty,
            reason: 'the owner holds no lock, so its folder goes',
          );
          expect(
            files,
            isNotEmpty,
            reason:
                'the live handle of an instance that holds its lock is kept',
          );
          await held.dispose();
        },
      );

      for (final (error, type) in [
        ('NoModificationAllowedError', 'a WriteError'),
        ('QuotaExceededError', 'a StorageFullError'),
      ]) {
        test('every call of the private file system refused in turn with '
            '$error: materialize is $type naming the key, no file stays, and '
            'the next handle works', () async {
          if (!web_backend.indexedDbBackendCanCreateWritable()) {
            markTestSkipped('this page makes no files');
            return;
          }
          final name = _name('refused$error');
          final a = _Layer(name);
          addTearDown(a.inner.dispose);
          addTearDown(a.plain.dispose);
          await a.layer.write('k', _text('plain bytes'));
          // The first handle decides that the page has files.
          await (await a.layer.materialize('k')).dispose();

          final files = _RefusingFiles();
          addTearDown(files.restore);
          final refused = <String?>{};
          for (final privateCopy in [false, true]) {
            final before = files.calls;
            final probe = await a.layer.materialize(
              'k',
              privateCopy: privateCopy,
            );
            final calls = files.calls - before;
            await probe.dispose();
            expect(calls, greaterThanOrEqualTo(8));
            for (var n = 1; n <= calls; n++) {
              files.refuseCall(n, error);
              Object? failure;
              try {
                await (await a.layer.materialize(
                  'k',
                  privateCopy: privateCopy,
                )).dispose();
              } catch (caught) {
                failure = caught;
              }
              final at = 'call $n of $calls (${files.refused})';
              refused.add(files.refused);
              expect(
                failure,
                error == 'QuotaExceededError'
                    ? isA<StorageFullError>()
                    : allOf(isA<WriteError>(), isNot(isA<StorageFullError>())),
                reason: at,
              );
              failure as WriteError;
              expect(failure.key, 'k', reason: at);
              expect('${failure.cause}', startsWith('$error: '), reason: at);
              expect(await _handleFiles(a.plainName), isEmpty, reason: at);
            }
          }
          expect(
            refused,
            containsAll([
              'getDirectory',
              'getDirectoryHandle',
              'getFileHandle',
              'createWritable',
              'write',
              'close',
              'getFile',
            ]),
          );
          files.restore();
          final handle = await a.layer.materialize('k');
          expect(await _bytesAt(handle), _text('plain bytes'));
          await handle.dispose();
        });
      }

      test("an error of the caller's own stream reaches the caller as it is, "
          'and leaves no file', () async {
        final backend = web_backend.IndexedDbBackend(
          databaseName: _name('ownstream'),
        );
        addTearDown(backend.dispose);
        final own = Exception('the source of the caller');
        Stream<List<int>> failing() async* {
          yield _text('plain');
          throw own;
        }

        await expectLater(
          backend.capabilities.materializer!.materializeStream(
            failing(),
            key: 'k',
          ),
          throwsA(same(own)),
        );
      });

      test('a live handle survives a sweep by another instance', () async {
        final name = _name('law3');
        final a = _Layer(name);
        addTearDown(a.inner.dispose);
        addTearDown(a.plain.dispose);
        await a.layer.write('k', _text('plain bytes'));
        final shared = await a.layer.materialize('k');
        final privateCopy = await a.layer.materialize('k', privateCopy: true);

        final b = _Layer(name);
        addTearDown(b.inner.dispose);
        addTearDown(b.plain.dispose);
        await b.inner.capabilities.leftovers!.sweep();
        await b.plain.capabilities.leftovers!.sweep();

        expect(await _bytesAt(shared), _text('plain bytes'));
        expect(await _bytesAt(privateCopy), _text('plain bytes'));
        await shared.dispose();
        await privateCopy.dispose();
      });

      test('a live handle survives a clock a year ahead and a sweep by another '
          'instance', () async {
        final name = _name('law3clock');
        final clock = _MovableClock(DateTime.utc(2026, 12, 16));
        final a = _Layer(name, clock: clock);
        addTearDown(a.inner.dispose);
        addTearDown(a.plain.dispose);
        await a.layer.write('k', _text('plain bytes'));
        final shared = await a.layer.materialize('k');
        final privateCopy = await a.layer.materialize('k', privateCopy: true);

        clock.wall = DateTime.utc(2027, 12, 16);
        final b = _Layer(name, clock: clock);
        addTearDown(b.inner.dispose);
        addTearDown(b.plain.dispose);
        await b.inner.capabilities.leftovers!.sweep();
        await b.plain.capabilities.leftovers!.sweep();

        expect(await _bytesAt(shared), _text('plain bytes'));
        expect(await _bytesAt(privateCopy), _text('plain bytes'));
        await shared.dispose();
        await privateCopy.dispose();
      });

      test('a handle outlives its backend: after the backend is disposed and a '
          'second instance sweeps, the handle still reads its bytes', () async {
        final name = _name('b2one');
        final a = _Layer(name);
        await a.layer.write('k', _text('held past dispose'));
        final shared = await a.layer.materialize('k');
        final privateCopy = await a.layer.materialize('k', privateCopy: true);
        await a.layer.dispose();
        await a.inner.dispose();
        await a.plain.dispose();

        final b = _Layer(name);
        addTearDown(b.inner.dispose);
        addTearDown(b.plain.dispose);
        await b.inner.capabilities.leftovers!.sweep();
        await b.plain.capabilities.leftovers!.sweep();

        expect(await _bytesAt(shared), _text('held past dispose'));
        expect(await _bytesAt(privateCopy), _text('held past dispose'));
        await shared.dispose();
        await privateCopy.dispose();
      });

      test('a handle disposed after its backend removes its file', () async {
        final name = _name('b2two');
        final a = _Layer(name);
        await a.layer.write('k', _text('released'));
        final handle = await a.layer.materialize('k', privateCopy: true);
        await a.inner.dispose();
        await a.plain.dispose();
        await handle.dispose();

        expect(await _handleFiles(a.plainName), isEmpty);
        final b = _Layer(name);
        addTearDown(b.inner.dispose);
        addTearDown(b.plain.dispose);
        await b.plain.capabilities.leftovers!.sweep();
        expect(await _handleFiles(a.plainName), isEmpty);
      });

      test('2.0.0 writes no key of its own into either store, after any mix of '
          'shared and privateCopy materializes and disposes', () async {
        final name = _name('law4');
        final a = _Layer(name);
        addTearDown(a.inner.dispose);
        addTearDown(a.plain.dispose);
        await a.layer.write('k', _text('one'));
        await a.layer.write('j', _text('two'));
        final h1 = await a.layer.materialize('k');
        final h2 = await a.layer.materialize('k', privateCopy: true);
        final h3 = await a.layer.materialize('j');
        await h1.dispose();

        expect((await listAll(a.plain, '')).map((o) => o.key), isEmpty);
        expect(
          (await listAll(a.inner, '')).map((o) => o.key),
          unorderedEquals([keys.encryptedStateKey, 'j', 'k']),
        );

        await h2.dispose();
        await h3.dispose();
        expect((await listAll(a.plain, '')).map((o) => o.key), isEmpty);
        expect(
          (await listAll(a.inner, '')).map((o) => o.key),
          unorderedEquals([keys.encryptedStateKey, 'j', 'k']),
        );
      });

      test('nothing at rest after the last dispose: the handle folder of the '
          'plaintext store holds no file', () async {
        final name = _name('law5');
        final notices = <String>[];
        final a = _Layer(name, onNotice: notices.add);
        addTearDown(a.inner.dispose);
        addTearDown(a.plain.dispose);
        await a.layer.write('k', _text('plain bytes'));
        final shared = await a.layer.materialize('k');
        final privateCopy = await a.layer.materialize('k', privateCopy: true);
        if (!web_backend.indexedDbBackendCanCreateWritable()) {
          for (final handle in [shared, privateCopy]) {
            expect(handle, isA<MaterializedUri>());
            expect(handle.uri.scheme, 'blob');
            expect(handle.isSnapshot, isTrue);
            expect(await _bytesAt(handle), _text('plain bytes'));
          }
          expect(await _handleFiles(a.plainName), isEmpty);
          expect(notices, hasLength(1));
          await shared.dispose();
          await privateCopy.dispose();
          return;
        }
        expect(await _handleFiles(a.plainName), isNotEmpty, reason: 'premise');

        await shared.dispose();
        await privateCopy.dispose();
        expect(await _handleFiles(a.plainName), isEmpty);
      });

      test(
        "a 1.0.0 leftover in the bucket is removed when the bucket opens, and "
        "a caller's own object is never taken for one",
        () async {
          final name = _name('law8');
          final raw = web_backend.IndexedDbBackend(databaseName: name);
          addTearDown(raw.dispose);
          await raw.write(
            'k.__decrypted.1700000000000000-0',
            _text('plaintext'),
            const WriteOptions(
              encrypt: false,
              metadata: {'source': 'decrypt-fresh'},
            ),
          );
          await raw.write(
            'own.__decrypted.x',
            _text('mine'),
            const WriteOptions(encrypt: false),
          );
          await raw.write(
            'shape.__decrypted.2-1',
            _text('mine too'),
            const WriteOptions(encrypt: false),
          );

          final a = _Layer(name);
          addTearDown(a.inner.dispose);
          addTearDown(a.plain.dispose);
          await a.layer.exists('k');

          final keys = (await listAll(a.inner, '')).map((o) => o.key).toSet();
          expect(keys, isNot(contains('k.__decrypted.1700000000000000-0')));
          expect(
            keys,
            containsAll(['own.__decrypted.x', 'shape.__decrypted.2-1']),
          );
        },
      );
    },
  );
}
