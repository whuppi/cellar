/// The work an `IndexedDbBackend` starts and no caller waits for: its sweeps,
/// the removal of a deleted volume, an open that a dispose overtakes. After
/// `dispose` has returned none of it calls the browser's storage, and none of
/// it leaves an error that nobody hears. Invoked ONLY by the web suite.
///
/// Each test stands at a call of the browser itself: [_Calls] tells when the
/// call is made, and holds it where the test asks for that.
library;

import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:cellar/src/backends/indexed_db/indexed_db_backend_web.dart'
    show indexedDbBackendCanCreateWritable;
import 'package:cellar/src/foundation/event_loop/event_loop.dart';
import 'package:test/test.dart';
import 'package:web/web.dart' as web;

import '../../../tool/compat/web/idb_io.dart' show databaseExists;
import '../../harness/hold.dart';
import '../../harness/step_log.dart';
import 'indexed_db_helpers.dart';

const _bound = Duration(seconds: 5);

int _databases = 0;

String _name() => 'cellar_dispose_work_${_databases++}';

/// Wraps the storage calls of the page. `hook(name, target)` runs before each
/// one; a promise it answers is awaited first, by the calls that answer a
/// promise themselves; a request that gets one is never made, and its answer
/// never comes.
const _wrap = r'''
const undo = [];
const wrap = (prototype, method, label, waits) => {
  const original = prototype[method];
  prototype[method] = function (...args) {
    const held = hook(label(args), this);
    if (waits && held) return held.then(() => original.apply(this, args));
    if (held) return {};
    return original.apply(this, args);
  };
  undo.push(() => { prototype[method] = original; });
};
wrap(IDBFactory.prototype, 'open', () => 'open', false);
wrap(IDBFactory.prototype, 'deleteDatabase', (a) => 'deleteDatabase ' + a[0], false);
wrap(IDBDatabase.prototype, 'transaction', (a) => 'transaction ' + (a[1] || 'readonly'), false);
wrap(IDBDatabase.prototype, 'close', () => 'close', false);
for (const m of ['get', 'getAll', 'getAllKeys', 'getKey', 'count', 'openCursor', 'openKeyCursor', 'put', 'add', 'delete', 'clear']) {
  wrap(IDBObjectStore.prototype, m, () => m, false);
}
wrap(StorageManager.prototype, 'getDirectory', () => 'getDirectory', true);
for (const m of ['getDirectoryHandle', 'removeEntry']) {
  wrap(FileSystemDirectoryHandle.prototype, m, (a) => m + ' ' + a[0], true);
}
return () => undo.reverse().forEach((f) => f());
''';

/// The storage calls the page makes while a test runs.
final class _Calls {
  _Calls() {
    final install = globalContext
        .getProperty<JSFunction>('Function'.toJS)
        .callAsConstructor<JSFunction>('hook'.toJS, _wrap.toJS);
    final restore = install.callAsFunction(null, _heard.toJS)! as JSFunction;
    addTearDown(() => restore.callAsFunction());
  }

  final List<String> _all = [];
  final Map<String, Completer<void>> _next = {};
  final Map<String, Hold> _holds = {};
  final Map<String, void Function(JSObject target)> _at = {};
  int? _returned;

  JSPromise? _heard(JSString label, JSObject target) {
    final call = label.toDart;
    _all.add(call);
    _at.remove(call)?.call(target);
    _next.remove(call)?.complete();
    return _holds.remove(call)?.arrive().toJS;
  }

  /// Completes when [call] is made next.
  Future<void> next(String call) =>
      (_next[call] ??= Completer<void>()).future.boundedStep(_bound, call);

  /// Holds the next [call]. One that answers a promise goes on at the release;
  /// one that answers a request stays without an answer for ever.
  Hold hold(String call) => _holds[call] = Hold();

  /// Runs [act] at the next [call], before the browser's own function.
  void at(String call, void Function(JSObject target) act) => _at[call] = act;

  /// Notes that the dispose has returned: [late] begins here.
  void returned() => _returned = _all.length;

  /// The calls since the dispose returned.
  List<String> get late => _all.sublist(_returned!);
}

/// What [body] leaves behind: the errors nobody heard, and the timers made.
Future<({List<Object> errors, List<Duration> timers})> _watched(
  Future<void> Function() body,
) async {
  final errors = <Object>[];
  final timers = <Duration>[];
  final done = Completer<void>();
  unawaited(
    runZonedGuarded(
      () => body().then(done.complete, onError: done.completeError),
      (error, stack) => errors.add(error),
      zoneSpecification: ZoneSpecification(
        createTimer: (self, parent, zone, duration, callback) {
          timers.add(duration);
          return parent.createTimer(zone, duration, callback);
        },
      ),
    ),
  );
  await done.future;
  // An error of a future reaches its zone in the turn it happens in.
  await eventLoopTurn();
  return (errors: errors, timers: timers);
}

/// Leaves in the store [name] a deleted volume that its tab had no time to
/// remove: the database, and the tombstone that names it.
Future<String> _leftVolume(String name) async {
  final seed = IndexedDbBackend(databaseName: name);
  await seed.exists('x');
  await seed.dispose();
  final volume = '${name}__volume__left';
  final made = Completer<void>();
  final request = web.window.indexedDB.open(volume);
  request.onsuccess = ((web.Event _) {
    (request.result! as web.IDBDatabase).close();
    made.complete();
  }).toJS;
  await made.future.boundedStep(_bound, 'the left database is made');
  await rawPut(
    name,
    'reserved',
    _tombstone(volume).toJS,
    {'name': volume, 'kind': 'delete', 'putAt': 1000}.jsify()!,
  );
  return volume;
}

String _tombstone(String volume) => 'volumes/.tombstone/$volume';

/// The folder of handle files of the database [name], made when it is missing.
Future<web.FileSystemDirectoryHandle> _handlesOf(String name) async {
  final options = web.FileSystemGetDirectoryOptions(create: true);
  final root = await web.window.navigator.storage.getDirectory().toDart;
  final all = await root.getDirectoryHandle('cellar-handles', options).toDart;
  return all.getDirectoryHandle('d-$name', options).toDart;
}

Future<bool> _hasFolder(
  web.FileSystemDirectoryHandle folder,
  String name,
) async {
  try {
    await folder.getDirectoryHandle(name).toDart;
    return true;
  } catch (_) {
    return false;
  }
}

/// A backend whose opening sweep has ended.
Future<IndexedDbBackend> _settled(String name) async {
  final backend = IndexedDbBackend(databaseName: name);
  addTearDown(backend.dispose);
  await backend.exists('x');
  await backend.capabilities.leftovers!.sweep();
  return backend;
}

/// A sweep a dispose overtakes may say so to its caller.
Future<void> _ended(Future<void> sweep) => sweep
    .then<void>((_) {}, onError: (Object _) {})
    .boundedStep(_bound, 'the sweep ends');

/// Registers the group.
void registerIndexedDbDisposeWorkTests() {
  group('the work of a disposed IndexedDbBackend', () {
    test(
      'a dispose while the opening sweep reads the deleted volumes: no error '
      'that nobody hears, no wait, and the volume stays for the next sweep',
      () async {
        final name = _name();
        final volume = await _leftVolume(name);
        final calls = _Calls();
        final reads = calls.next('getAllKeys');
        final left = await _watched(() async {
          final backend = IndexedDbBackend(databaseName: name);
          await backend.exists('x');
          await reads;
          await backend.dispose();
          calls.returned();
        });
        expect(left.errors, isEmpty, reason: 'errors that nobody heard');
        expect(
          left.timers.where((wait) => wait != const Duration(seconds: 5)),
          isEmpty,
          reason:
              'a timer beside the bound of the dispose: a removal was asked',
        );
        expect(calls.late, isEmpty, reason: 'calls after the dispose');
        expect(await databaseExists(volume), isTrue);

        final next = await _settled(name);
        expect(await databaseExists(volume), isFalse);
        expect(
          await rawGet(name, 'reserved', _tombstone(volume).toJS),
          isNull,
          reason: 'the next sweep removes what this one left',
        );
        await next.dispose();
      },
    );

    test('a dispose while a second sweep reads the deleted volumes: no call '
        'after it', () async {
      final name = _name();
      final volume = await _leftVolume(name);
      final calls = _Calls();
      final backend = await _settled(name);
      await rawPut(
        name,
        'reserved',
        _tombstone(volume).toJS,
        {'name': volume, 'kind': 'delete', 'putAt': 1000}.jsify()!,
      );
      final reads = calls.next('getAllKeys');
      final sweep = _ended(backend.capabilities.leftovers!.sweep());
      await reads;
      await backend.dispose();
      calls.returned();
      await sweep;
      expect(calls.late, isEmpty, reason: 'calls after the dispose');
    });

    test(
      'a dispose while a second sweep looks for the handle files of an '
      'instance that is gone: no call after it, and the folder stays',
      () async {
        final name = _name();
        final backend = await _settled(name);
        final handles = await _handlesOf(name);
        const gone = '00000000000000aa';
        await handles
            .getDirectoryHandle(
              gone,
              web.FileSystemGetDirectoryOptions(create: true),
            )
            .toDart;
        final calls = _Calls();
        final files = calls.hold('getDirectory');
        final sweep = _ended(backend.capabilities.leftovers!.sweep());
        await files.reached.boundedStep(_bound, 'the sweep asks for the files');
        final closed = calls.next('close');
        final disposed = backend.dispose().then((_) => calls.returned());
        await closed;
        // A dispose that waits for nothing more has returned by now.
        await eventLoopTurn();
        files.release();
        await disposed;
        await sweep;
        expect(calls.late, isEmpty, reason: 'calls after the dispose');
        expect(await _hasFolder(handles, gone), isTrue);

        await (await _settled(name)).dispose();
        expect(
          await _hasFolder(handles, gone),
          isFalse,
          reason: 'the next sweep removes what this one left',
        );
      },
    );

    test('a dispose while the folder of a deleted volume is being removed: no '
        'call after it', () async {
      final name = _name();
      final backend = await _settled(name);
      final volumes = backend.capabilities.volumes!;
      if (!(await volumes.forms()).contains(VolumeForm.directory)) {
        markTestSkipped('this page has no origin private file system');
        return;
      }
      await volumes.create('v', form: VolumeForm.directory);
      final calls = _Calls();
      final files = calls.hold('getDirectory');
      await volumes.delete('v');
      await files.reached.boundedStep(_bound, 'the removal asks for the files');
      final closed = calls.next('close');
      final disposed = backend.dispose().then((_) => calls.returned());
      await closed;
      await eventLoopTurn();
      files.release();
      await disposed;
      // The removal has no caller to end for. The browser answers in turn, so
      // it has got as far as this walk of the same folders, and one step more.
      for (var i = 0; i < 2; i++) {
        final root = await web.window.navigator.storage.getDirectory().toDart;
        final all = await root.getDirectoryHandle('cellar-volumes').toDart;
        await all.getDirectoryHandle('d-$name').toDart;
      }
      expect(
        calls.late.where((call) => call.startsWith('removeEntry')),
        isEmpty,
        reason: 'the folder is removed after the dispose',
      );
    });

    test('a dispose while the open waits for the browser: the connection that '
        'comes later is closed, and nothing is read from it', () async {
      final name = _name();
      await (await _settled(name)).dispose();
      final calls = _Calls();
      final backend = IndexedDbBackend(databaseName: name);
      final asked = calls.next('open');
      final call = expectLater(backend.exists('x'), throwsStateError);
      await asked;
      final closed = calls.next('close');
      await backend.dispose();
      calls.returned();
      await call;
      await closed;
      expect(calls.late, ['close'], reason: 'calls after the dispose');
    });

    test('a dispose at the version change of a newer build: no open after '
        'it', () async {
      final name = _name();
      final backend = await _settled(name);
      final calls = _Calls();
      final closed = calls.next('close');
      final upgraded = Completer<void>();
      final request = web.window.indexedDB.open(name, 900000);
      request.onsuccess = ((web.Event _) {
        (request.result! as web.IDBDatabase).close();
        upgraded.complete();
      }).toJS;
      await closed;
      await backend.dispose();
      calls.returned();
      await upgraded.future.boundedStep(_bound, 'the newer build has it');
      await eventLoopTurn();
      expect(calls.late, ['close'], reason: 'calls after the dispose');
    });

    // The browser may never answer. Each case stops one call of the work a
    // dispose waits for; the timer of the bound is run at once.
    void unheard(Future<void> work) =>
        unawaited(work.then<void>((_) {}, onError: (Object _) {}));
    void sweep(IndexedDbBackend backend) =>
        unheard(backend.capabilities.leftovers!.sweep());
    final stuck = <String, (String, FutureOr<void> Function(IndexedDbBackend))>{
      'the opening sweep, at its read of the deleted volumes': (
        'getAllKeys',
        (backend) async => backend.exists('x'),
      ),
      'a later sweep, at its read of the deleted volumes': (
        'getAllKeys',
        sweep,
      ),
      'a later sweep, at the folder of the handle files': (
        'getDirectory',
        sweep,
      ),
      'the removal of the folder of a deleted volume': (
        'getDirectory',
        (backend) => backend.capabilities.volumes!.delete('v'),
      ),
      'a materialized object, at the folder of its file': (
        'getDirectory',
        (backend) => unheard(
          backend.capabilities.materializer!
              .materializeStream(Stream.value([1]), key: 'k')
              .then((handle) => handle.dispose()),
        ),
      ),
    };
    for (final MapEntry(key: what, value: (call, start)) in stuck.entries) {
      test('the browser never answers $what: the dispose returns at its bound, '
          'and a late answer starts nothing', () async {
        final materializes = what.startsWith('a materialized');
        if (materializes && !indexedDbBackendCanCreateWritable()) {
          markTestSkipped('this page makes no file for a handle');
          return;
        }
        final name = _name();
        final opening = what.startsWith('the opening sweep');
        final timers = <Duration>[];
        await runZoned(
          () async {
            final IndexedDbBackend backend;
            if (opening) {
              await (await _settled(name)).dispose();
              backend = IndexedDbBackend(databaseName: name);
            } else {
              backend = await _settled(name);
              if (what.contains('deleted volume')) {
                await backend.capabilities.volumes!.create(
                  'v',
                  form: VolumeForm.directory,
                );
              }
            }
            final calls = _Calls();
            final held = calls.hold(call);
            await start(backend);
            await held.reached.boundedStep(
              const Duration(seconds: 6),
              'the call is made',
            );
            await backend.dispose().boundedStep(
              const Duration(seconds: 8),
              'the dispose returns within its bound of five seconds',
            );
            calls.returned();
            expect(timers, contains(const Duration(seconds: 5)));
            timers.clear();
            await backend.dispose();
            expect(timers, isEmpty, reason: 'a second dispose waited again');
            held.release();
            for (var i = 0; i < 2; i++) {
              await _handlesOf(name);
              await eventLoopTurn();
            }
            if (materializes) return;
            expect(
              calls.late.where(
                (call) =>
                    call.startsWith('removeEntry') ||
                    call.startsWith('get') &&
                        !call.startsWith('getDirectory') ||
                    call.startsWith('transaction') ||
                    call.startsWith('deleteDatabase'),
              ),
              isEmpty,
              reason: 'calls after the dispose',
            );
          },
          zoneSpecification: ZoneSpecification(
            createTimer: (self, parent, zone, duration, callback) {
              timers.add(duration);
              final early = duration == const Duration(seconds: 5);
              return parent.createTimer(
                zone,
                early ? Duration.zero : duration,
                callback,
              );
            },
          ),
        );
      });
    }

    test('a cellar of two buckets whose browser never answers: the bounds of '
        'its two backends run side by side', () async {
      final name = _name();
      final calls = _Calls();
      final both = Completer<void>();
      var stuck = 0;
      // Every read of the deleted volumes stays without an answer: the opening
      // sweep of each bucket.
      void hold(JSObject _) {
        calls.hold('getAllKeys');
        calls.at('getAllKeys', hold);
        if (++stuck == 2) both.complete();
      }

      calls.at('getAllKeys', hold);
      final cellar = Cellar(
        name: name,
        defaultBucket: 'one',
        buckets: const {'one': BucketConfig(), 'two': BucketConfig()},
      );
      await cellar.open();
      await both.future.boundedStep(_bound, 'both opening sweeps are stuck');

      final bounds = <({Timer timer, void Function() end})>[];
      final disposed = runZoned(
        cellar.dispose,
        zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, duration, callback) {
            final timer = parent.createTimer(zone, duration, callback);
            if (duration == _bound) bounds.add((timer: timer, end: callback));
            return timer;
          },
        ),
      );
      Future<int> running() async {
        for (var i = 0; i < 20; i++) {
          await eventLoopTurn();
        }
        return bounds.where((bound) => bound.timer.isActive).length;
      }

      final atOnce = await running();
      // Each bound is ended here, so the test waits for none.
      while (await running() > 0) {
        for (final bound in [...bounds]) {
          if (!bound.timer.isActive) continue;
          bound.timer.cancel();
          bound.end();
        }
      }
      await disposed.boundedStep(_bound, 'the dispose returns');
      expect(atOnce, 2, reason: 'one backend waits for the bound of another');
    });

    test('a removal that fails for its own reason is told, and the volume '
        'stays for the next sweep', () async {
      final name = _name();
      final volume = await _leftVolume(name);
      final notices = <StorageNotice>[];
      final told = Completer<void>();
      final heard = told.future.boundedStep(_bound, 'the notice comes');
      final calls = _Calls();
      final left = await _watched(() async {
        final backend = IndexedDbBackend(
          databaseName: name,
          onNotice: (notice) {
            notices.add(notice);
            told.complete();
          },
        );
        // The browser takes the connection away while the sweep reads, and
        // refuses every open until the notice has come.
        var refuses = true;
        void refuse(JSObject _) {
          if (!refuses) return;
          calls.at('open', refuse);
          throw StateError('the browser refuses');
        }

        void takeAway(JSObject target) {
          final store = target as web.IDBObjectStore;
          if (store.name != 'reserved') {
            calls.at('getAll', takeAway);
            return;
          }
          final lost = store.transaction.db;
          lost.dispatchEvent(web.Event('close'));
          // As the browser has: it ends once this read has.
          lost.close();
          calls.at('open', refuse);
        }

        calls.at('getAll', takeAway);
        await backend.exists('x');
        await heard;
        refuses = false;
        await backend.dispose();
      });
      expect(left.errors, isEmpty, reason: 'errors that nobody heard');
      expect(notices.map((notice) => notice.message), [contains(volume)]);
      expect(await databaseExists(volume), isTrue);
    });

    test('a page whose lock manager refuses the question who holds a store: no '
        'error that nobody hears', () async {
      final name = _name();
      await (await _settled(name)).dispose();
      final errors = <Object>[];
      final polls = <void Function()>[];
      final asked = _refuseLocks();
      await runZonedGuarded(
        () async {
          final backend = IndexedDbBackend(databaseName: name);
          final call = backend.exists('x');
          // The poll of a pending open, a second early.
          polls.single();
          expect(asked(), isPositive);
          await call;
          await backend.dispose();
          await eventLoopTurn();
        },
        (error, stack) => errors.add(error),
        zoneSpecification: ZoneSpecification(
          createPeriodicTimer: (self, parent, zone, period, callback) {
            final timer = parent.createPeriodicTimer(zone, period, callback);
            polls.add(() => callback(timer));
            return timer;
          },
        ),
      );
      expect(errors, isEmpty, reason: 'errors that nobody heard');
    });
  });
}

/// Makes `navigator.locks` refuse every request, as a page that is going away
/// does, and answers how often it was asked.
int Function() _refuseLocks() {
  final navigator = web.window.navigator as JSObject;
  final object = globalContext.getProperty<JSObject>('Object'.toJS);
  var asked = 0;
  final manager = JSObject()
    ..['request'] = ((JSAny? _, JSAny? _, [JSAny? _]) {
      asked++;
      return Future<JSAny?>.error(StateError('the page is going away')).toJS;
    }).toJS;
  object.callMethod(
    'defineProperty'.toJS,
    navigator,
    'locks'.toJS,
    JSObject()
      ..['value'] = manager
      ..['configurable'] = true.toJS,
  );
  addTearDown(() => navigator.delete('locks'.toJS));
  return () => asked;
}
