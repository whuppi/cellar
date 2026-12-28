/// A move's copy that a crash left beside the old object is checked before the
/// old object goes. Each case runs where the current store has conditions and
/// where it has none.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/src/decorators/chunked_upgrade/chunked_backend_upgrade.dart'
    show chunkedBackendUpgradeDrained;
import 'package:cellar/src/rules/reserved_metadata.dart' show metaCarriedEtag;
import 'package:test/test.dart';

import '../harness/in_memory_backend.dart';
import '../harness/part_stacks.dart';
import '../harness/timeouts.dart';

final Uint8List _whole = Uint8List.fromList([for (var i = 0; i < 90; i++) i]);
final Uint8List _bad = Uint8List.fromList([for (var i = 0; i < 90; i++) 7]);

/// Writes the old object `k`: two chunks and the manifest that names them.
Future<void> writeOldK(StorageBackend old, Uint8List body) async {
  const first = 40;
  await old.write('k__g0__c0', Uint8List.sublistView(body, 0, first));
  await old.write('k__g0__c1', Uint8List.sublistView(body, first));
  await old.write(
    'k__manifest',
    Uint8List(0),
    WriteOptions(
      metadata: {
        'n': '1',
        'generation': '0',
        'chunkCount': '2',
        'totalSize': '${body.length}',
      },
    ),
  );
}

/// Whether `k` is held by its old manifest and by a move's copy at once.
Future<bool> heldTwice(StorageBackend old, StorageBackend current) async {
  final manifest = await old.head('k__manifest');
  final copy = await current.head('k');
  return manifest != null &&
      manifest.metadata.containsKey('generation') &&
      copy != null &&
      copy.metadata.containsKey(metaCarriedEtag);
}

/// The one crash of a run: the change numbered [at], counted over every store
/// that shares this, and every call after it fails.
final class _Crash {
  _Crash([this.at]);

  final int? at;
  int changes = 0;
  bool dead = false;

  void call() {
    if (dead) throw StateError('the app is gone');
  }

  void change() {
    call();
    if (++changes == at) {
      dead = true;
      call();
    }
  }
}

/// A store that counts its reads of bodies, and ends at its [_crash].
final class _Store extends ForwardingBackend {
  _Store(super.inner, this._crash);

  final _Crash _crash;

  /// The keys whose bodies were read, in order.
  final List<String> bodies = [];

  @override
  BackendCapabilities get capabilities => inner.capabilities;

  @override
  Future<ObjectInfo?> head(String key) async {
    _crash();
    return super.head(key);
  }

  @override
  Future<Uint8List> read(String key) async {
    _crash();
    bodies.add(key);
    return super.read(key);
  }

  @override
  Stream<List<int>> readStream(String key) async* {
    _crash();
    bodies.add(key);
    yield* super.readStream(key);
  }

  @override
  Future<void> write(
    String key,
    Uint8List bytes, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    _crash.change();
    return super.write(key, bytes, options);
  }

  @override
  Future<void> writeStream(
    String key,
    Stream<List<int>> byteStream, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    _crash.change();
    return super.writeStream(key, byteStream, options);
  }

  @override
  Future<void> replaceMetadata(
    String key, {
    String? contentType,
    Map<String, String> metadata = const {},
    String? ifMatch,
  }) async {
    _crash.change();
    return super.replaceMetadata(
      key,
      contentType: contentType,
      metadata: metadata,
      ifMatch: ifMatch,
    );
  }

  @override
  Future<void> delete(String key, {String? ifMatch}) async {
    _crash.change();
    return super.delete(key, ifMatch: ifMatch);
  }
}

/// A current store that runs [before] ahead of a metadata change, and says when
/// a streamed write committed.
final class _Interleaved extends ForwardingBackend {
  _Interleaved(super.inner);

  Future<void> Function()? before;
  final Completer<void> committed = Completer<void>();

  @override
  BackendCapabilities get capabilities => inner.capabilities;

  @override
  Future<void> writeStream(
    String key,
    Stream<List<int>> byteStream, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    await super.writeStream(key, byteStream, options);
    committed.complete();
  }

  @override
  Future<void> replaceMetadata(
    String key, {
    String? contentType,
    Map<String, String> metadata = const {},
    String? ifMatch,
  }) async {
    await before?.call();
    return super.replaceMetadata(
      key,
      contentType: contentType,
      metadata: metadata,
      ifMatch: ifMatch,
    );
  }
}

/// A store whose listing is empty, so a drain over it finds no key.
final class _NoWalk extends ForwardingBackend {
  _NoWalk(super.inner);

  @override
  BackendCapabilities get capabilities => inner.capabilities;

  @override
  Stream<ObjectEntry> walk(String prefix, {bool withInfo = false}) =>
      const Stream.empty();
}

Future<ChunkedBackendUpgrade> _drained(
  StorageBackend old,
  StorageBackend current,
) async {
  final upgrade = ChunkedBackendUpgrade(oldStore: old, current: current);
  await chunkedBackendUpgradeDrained(upgrade);
  return upgrade;
}

void runChunkUncheckedCopyBattery() {
  final stores = <String, StorageBackend Function({required bool conditions})>{
    'memory': ({required conditions}) =>
        InMemoryBackend(conditions: conditions),
    'part store': ({required conditions}) =>
        partStoreBackend(conditions: conditions),
  };
  for (final MapEntry(key: kind, value: make) in stores.entries) {
    for (final conditions in [true, false]) {
      group('a copy a crash left, $kind, '
          '${conditions ? 'with' : 'without'} conditions', () {
        late StorageBackend old;
        late StorageBackend current;

        setUp(() async {
          old = make(conditions: conditions);
          current = make(conditions: conditions);
          await writeOldK(old, _whole);
        });

        /// Leaves the copy of `k` beside its old object, as a crash before the
        /// removal record does, with [bytes] as what the store now answers.
        Future<void> leaveCopy(Uint8List bytes) async {
          final crash = _Crash(2);
          await expectLater(
            _drained(_Store(old, crash), _Store(current, crash)),
            throwsStateError,
          );
          expect(await heldTwice(old, current), isTrue);
          if (bytes != _whole) {
            final copy = (await current.head('k'))!;
            await current.write(
              'k',
              bytes,
              WriteOptions(metadata: copy.metadata),
            );
          }
        }

        test('a bad copy goes, and the old object moves again', () async {
          await leaveCopy(_bad);

          final next = await _drained(old, current);

          expect(await next.read('k'), _whole);
          expect((await next.head('k'))!.metadata, {'n': '1'});
          expect(await old.exists('k__manifest'), isFalse);
        }, timeout: t(10));

        test('a good copy stays as it is, and the old side goes', () async {
          await leaveCopy(_whole);
          final crash = _Crash();
          final counted = _Store(current, crash);

          final next = await _drained(old, counted);

          expect(crash.changes, 0, reason: 'the copy is not written again');
          expect(counted.bodies, ['k'], reason: 'the check read it once');
          expect(await next.read('k'), _whole);
          expect(await old.exists('k__manifest'), isFalse);
          expect(await old.exists('k__g0__c0'), isFalse);
        }, timeout: t(10));

        test('a metadata change checks a bad copy first', () async {
          await leaveCopy(_bad);
          // The drain finds nothing to walk: the change alone meets the copy.
          final next = ChunkedBackendUpgrade(
            oldStore: _NoWalk(old),
            current: current,
          );

          await next.replaceMetadata('k', metadata: {'n': '2'});

          expect(await next.read('k'), _whole);
          expect((await next.head('k'))!.metadata, {'n': '2'});
          await _drained(old, current);
          expect(await current.read('k'), _whole);
        }, timeout: t(10));

        test('a metadata change of a copy while this instance streams a write '
            'of the key is seen', () async {
          await leaveCopy(_whole);
          final next = ChunkedBackendUpgrade(
            oldStore: _NoWalk(old),
            current: current,
          );
          final started = Completer<void>();
          final go = Completer<void>();
          Stream<List<int>> body() async* {
            yield _bad;
            started.complete();
            await go.future;
          }

          final writing = next.writeStream('k', body());
          await started.future;
          await next.replaceMetadata('k', metadata: {'n': '2'});

          expect((await next.head('k'))!.metadata, {'n': '2'});
          expect(await next.read('k'), _whole);
          go.complete();
          await writing;
          expect(await next.read('k'), _bad);
        }, timeout: t(10));

        // Over a store with conditions the change checks the copy by a move.
        if (!conditions) {
          test('a metadata change of a bad copy beside an open streamed write '
              'fails, and the old bytes come back when that write '
              'fails', () async {
            await leaveCopy(_bad);
            final stored = (await current.head('k'))!.metadata;
            final next = ChunkedBackendUpgrade(
              oldStore: _NoWalk(old),
              current: current,
            );
            final started = Completer<void>();
            final go = Completer<void>();
            Stream<List<int>> body() async* {
              yield _bad;
              started.complete();
              await go.future;
              throw StateError('the source broke');
            }

            final writing = expectLater(
              next.writeStream('k', body()),
              throwsA(anything),
            );
            await started.future;
            Object? thrown;
            try {
              await next.replaceMetadata('k', metadata: {'n': '2'});
            } on WriteError catch (error) {
              thrown = error;
            }
            final after = (await current.head('k'))!.metadata;
            go.complete();
            await writing;

            final reopened = await _drained(old, current);
            expect(await reopened.read('k'), _whole);
            expect(thrown, isA<WriteError>().having((e) => e.key, 'key', 'k'));
            expect(after, stored, reason: 'the refused change changed nothing');
          }, timeout: t(10));

          test('a streamed write that commits just before a metadata change of '
              'a copy stays, when the app dies before the old side '
              'goes', () async {
            await leaveCopy(_whole);
            final crash = _Crash();
            final store = _Interleaved(current);
            final next = ChunkedBackendUpgrade(
              oldStore: _Store(_NoWalk(old), crash),
              current: store,
            );
            final user = Uint8List.fromList(List.filled(33, 5));
            final started = Completer<void>();
            final go = Completer<void>();
            Stream<List<int>> body() async* {
              yield user;
              started.complete();
              await go.future;
            }

            final writing = next.writeStream('k', body());
            await started.future;
            store.before = () async {
              go.complete();
              await store.committed.future;
              crash.dead = true;
            };
            final done = expectLater(writing, throwsStateError);
            await next.replaceMetadata('k', metadata: {'n': '2'});
            await done;

            final reopened = await _drained(old, current);
            expect(await reopened.read('k'), user);
          }, timeout: t(10));
        }

        test("a user's object beside an old one is not read, and the old side "
            'goes', () async {
          await current.write('k', _bad);
          final crash = _Crash();
          final counted = _Store(current, crash);
          final countedOld = _Store(old, _Crash());

          final next = await _drained(countedOld, counted);

          expect(counted.bodies, isEmpty);
          expect(countedOld.bodies, isEmpty);
          expect(crash.changes, 0);
          expect(await next.read('k'), _bad);
          expect(await old.exists('k__manifest'), isFalse);
        }, timeout: t(10));

        test('an open with no copy left reads each body once to copy it and '
            'once to check it, and no body when nothing is old', () async {
          final counted = _Store(current, _Crash());
          final countedOld = _Store(old, _Crash());

          await _drained(countedOld, counted);
          expect(countedOld.bodies, ['k__g0__c0', 'k__g0__c1']);
          expect(counted.bodies, ['k']);

          countedOld.bodies.clear();
          counted.bodies.clear();
          await _drained(countedOld, counted);
          expect(countedOld.bodies, isEmpty);
          expect(counted.bodies, isEmpty);
        }, timeout: t(10));

        for (final oneStore in [false, true]) {
          test('a crash before every change of the upgrade, in '
              '${oneStore ? 'one store' : 'two stores'}: the good bytes stay '
              'until a checked copy stands', () async {
            var twice = 0;
            for (var at = 1; ; at++) {
              final from = make(conditions: conditions);
              final to = oneStore ? from : make(conditions: conditions);
              await writeOldK(from, _whole);
              final crash = _Crash(at);
              final fromStore = _Store(from, crash);
              final toStore = oneStore ? fromStore : _Store(to, crash);
              try {
                await _drained(fromStore, toStore);
              } on StateError {
                // The crash.
              }
              if (await heldTwice(from, to)) {
                twice++;
                // Whatever the store answers for the copy, the old object is
                // still there to compare it with.
                final copy = (await to.head('k'))!;
                await to.write(
                  'k',
                  _bad,
                  WriteOptions(metadata: copy.metadata),
                );
              }
              final next = await _drained(from, to);
              expect(await next.read('k'), _whole, reason: 'a crash at $at');
              expect((await next.head('k'))!.metadata, {
                'n': '1',
              }, reason: 'a crash at $at');
              if (!crash.dead) break;
            }
            expect(twice, greaterThan(0), reason: 'no crash left a copy');
          }, timeout: t(20));
        }
      });
    }
  }
}
