/// IndexedDB Blob-URL materialization — browser-only by nature: the
/// handles are Blob URLs served by the real browser, verified through
/// actual fetch(). Invoked ONLY by the web suite.
library;

import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/src/backends/indexed_db/browser/web_locks_coordination.dart';
import 'package:cellar/src/backends/indexed_db/indexed_db_backend_web.dart'
    as web_backend
    show indexedDbBackendCanCreateWritable, indexedDbBackendPutHandlesInBlobs;
import 'package:cellar/src/decorators/encrypted/format/encrypted_ladder.dart'
    show decryptTempMarker;
import 'package:test/test.dart';
import 'package:web/web.dart' as web;

import '../../harness/heard_by_zone.dart';
import '../../harness/test_encryption.dart';
import '../../harness/timeouts.dart';
import 'indexed_db_helpers.dart';

void runIndexedDbBlobBattery() {
  group('IndexedDbBackend materialize (Blob URL)', () {
    test('multi-chunk object round-trips through fetch()', () async {
      final backend = IndexedDbBackend(databaseName: 'cellar_blob_roundtrip');
      addTearDown(backend.dispose);

      // 200 KiB at the 64 KiB default chunk size — four chunk records
      // assembled into one Blob.
      final data = Uint8List.fromList(
        List<int>.generate(200 * 1024, (i) => i & 0xFF),
      );
      await backend.write(
        'media/clip',
        data,
        const WriteOptions(contentType: 'application/octet-stream'),
      );

      final handle = await backend.capabilities.materializer!.materialize(
        'media/clip',
      );
      expect(handle.uri.scheme, 'blob');
      expect(handle, isA<MaterializedUri>());
      expect(handle.isSnapshot, isTrue);

      // Fetch the Blob URL back — proves the browser can actually serve
      // the assembled bytes, not just that a URL string exists.
      final response = await web.window
          .fetch(handle.uri.toString().toJS)
          .toDart;
      final buffer = await response.arrayBuffer().toDart;
      expect(buffer.toDart.asUint8List(), equals(data));

      final supportsRange = await _blobUrlSupportsRange();
      final ranged = await web.window
          .fetch(
            handle.uri.toString().toJS,
            web.RequestInit(
              headers: web.Headers()
                ..append(
                  'Range',
                  'bytes=${data.length - 16}-${data.length - 1}',
                ),
            ),
          )
          .toDart;
      final rangedBuffer = await ranged.arrayBuffer().toDart;
      if (supportsRange) {
        expect(ranged.status, 206);
        expect(
          rangedBuffer.toDart.asUint8List(),
          equals(data.sublist(data.length - 16)),
        );
      } else {
        expect(ranged.status, 200);
        expect(rangedBuffer.toDart.asUint8List(), equals(data));
      }

      await handle.dispose();
    });

    test(
      'the uri text is the blob URL of this page, character for character',
      () async {
        final backend = IndexedDbBackend(databaseName: 'cellar_blob_uri_text');
        addTearDown(backend.dispose);
        final data = Uint8List.fromList(
          List<int>.generate(1000, (i) => i & 0xFF),
        );
        await backend.write('media/clip', data);

        final handle = await backend.capabilities.materializer!.materialize(
          'media/clip',
        );
        addTearDown(handle.dispose);
        final text = handle.uri.toString();
        expect(text, startsWith('blob:'));
        expect(text, contains(web.window.location.origin));
        expect(await _bytesOf(handle), data);
      },
      timeout: t(30),
    );

    test(
      'a 600 MiB object is materialized and its last bytes read through the URL',
      () async {
        final backend = IndexedDbBackend(databaseName: 'cellar_blob_large');
        addTearDown(backend.dispose);

        const pieceSize = 4 * 1024 * 1024;
        const pieces = 150;
        const total = pieceSize * pieces;
        // Reserve room beyond the object's own bytes for IndexedDB records
        // and staging around the parts before promising the success path.
        const headroomMargin = 64 * 1024 * 1024;
        final bool? fits = _hasStorageEstimate()
            ? await _headroomFits(total + headroomMargin)
            : null;
        final expectedTail = Uint8List.fromList(
          List<int>.generate(16, (i) => 0xA0 + i),
        );

        // One 4 MiB piece at a time, so the test never holds the object.
        Stream<List<int>> object() async* {
          for (var i = 0; i < pieces; i++) {
            final piece = Uint8List(pieceSize)..fillRange(0, pieceSize, i);
            if (i == pieces - 1) {
              piece.setRange(pieceSize - 16, pieceSize, expectedTail);
            }
            yield piece;
          }
        }

        if (fits == false) {
          await expectLater(
            backend.writeStream('media/large', object()),
            throwsA(isA<StorageFullError>()),
          );
          await _expectFullStore(backend);
          return;
        }
        if (fits == null) {
          try {
            await backend.writeStream('media/large', object());
          } on StorageFullError {
            await _expectFullStore(backend);
            return;
          }
          await _expectStoredAndReadable(backend, total, expectedTail);
          return;
        }

        await backend.writeStream('media/large', object());
        await _expectStoredAndReadable(backend, total, expectedTail);
      },
      // The test writes 600 MiB twice, so its time follows the disk: 6.8 to 21.7 s over eight runs on one machine, the slow ones beside another suite or right after another run of this test. The bound is 60, the longest a test may state: 2.8 times the slowest run.
      timeout: t(60),
    );

    test('the handle is a blob URL of a file, with the content type', () async {
      final backend = IndexedDbBackend(databaseName: 'cellar_blob_file');
      addTearDown(backend.dispose);
      final data = Uint8List.fromList(
        List<int>.generate(1000, (i) => i & 0xFF),
      );
      await backend.write(
        'media/clip',
        data,
        const WriteOptions(contentType: 'audio/mpeg'),
      );

      final handle = await backend.capabilities.materializer!.materialize(
        'media/clip',
      );
      addTearDown(handle.dispose);
      expect(handle.uri.scheme, 'blob');
      expect(handle, isA<MaterializedUri>());
      expect(handle.isSnapshot, isTrue);
      final response = await _fetch(handle);
      expect(response.headers.get('content-type'), 'audio/mpeg');
      expect((await response.arrayBuffer().toDart).toDart.asUint8List(), data);
    });

    test('a handle is one file until it is released, once', () async {
      const databaseName = 'cellar_blob_lifecycle';
      final backend = IndexedDbBackend(databaseName: databaseName);
      addTearDown(backend.dispose);
      final bytes = Uint8List.fromList([1, 2, 3]);

      final handle = await backend.capabilities.materializer!.materializeStream(
        Stream.value(bytes),
        key: 'k',
      );
      expect(await _handleFiles(databaseName), hasLength(_filesOf(1)));
      expect(await _bytesOf(handle), bytes);
      await handle.dispose();
      expect(await _handleFiles(databaseName), isEmpty);
      await handle.dispose();
      expect(await _handleFiles(databaseName), isEmpty);
    });

    test('an overwrite or a delete leaves a held handle as it was', () async {
      final backend = IndexedDbBackend(databaseName: 'cellar_blob_snapshot');
      addTearDown(backend.dispose);
      final first = Uint8List.fromList(
        List<int>.generate(70000, (i) => i & 0xFF),
      );
      await backend.write('k', first);
      final handle = await backend.capabilities.materializer!.materialize('k');
      addTearDown(handle.dispose);

      await backend.write('k', Uint8List.fromList([9, 9, 9]));
      expect(await _bytesOf(handle), first);
      await backend.delete('k');
      expect(await _bytesOf(handle), first);
    });

    test('two handles of one key release alone', () async {
      const databaseName = 'cellar_blob_two';
      final backend = IndexedDbBackend(databaseName: databaseName);
      addTearDown(backend.dispose);
      final data = Uint8List.fromList([4, 5, 6]);
      await backend.write('k', data);

      final one = await backend.capabilities.materializer!.materialize('k');
      final two = await backend.capabilities.materializer!.materialize('k');
      addTearDown(two.dispose);
      expect(await _bytesOf(one), data);
      expect(await _bytesOf(two), data);
      await one.dispose();
      await expectLater(_fetch(one), throwsA(anything));
      expect(await _bytesOf(two), data);
    });

    test('a missing key is not found and leaves no file', () async {
      const databaseName = 'cellar_blob_missing';
      final backend = IndexedDbBackend(databaseName: databaseName);
      addTearDown(backend.dispose);

      await expectLater(
        backend.capabilities.materializer!.materialize('nothing'),
        throwsA(isA<ObjectNotFoundError>()),
      );
      expect(await _handleFiles(databaseName), isEmpty);
    });

    test(
      'the sweep removes the folder of a gone instance and no live one',
      () async {
        const databaseName = 'cellar_blob_sweep';
        final backend = IndexedDbBackend(databaseName: databaseName);
        addTearDown(backend.dispose);
        final own = await backend.capabilities.materializer!.materializeStream(
          Stream.value(Uint8List.fromList([1])),
          key: 'own',
        );
        addTearDown(own.dispose);

        const gone = 'aaaaaaaaaaaaaaaa';
        const alive = 'bbbbbbbbbbbbbbbb';
        await _plantInstance(databaseName, gone);
        await _plantInstance(databaseName, alive);
        final held = Completer<void>();
        final letGo = Completer<void>();
        final released = web.window.navigator.locks
            .request(
              handleLockName(databaseName, alive),
              ((JSAny? lock) {
                held.complete();
                return letGo.future.then<JSAny?>((_) => null).toJS;
              }).toJS,
            )
            .toDart;
        await held.future;

        await backend.capabilities.leftovers!.sweep();
        final remaining = await _handleFiles(databaseName);
        expect(remaining.where((f) => f.startsWith('$gone/')), isEmpty);
        expect(remaining.where((f) => f.startsWith('$alive/')), hasLength(1));
        expect(remaining, hasLength(1 + _filesOf(1)));

        letGo.complete();
        await released;
        await backend.capabilities.leftovers!.sweep();
        expect(
          (await _handleFiles(databaseName))
              .where((f) => f.startsWith('$alive/')),
          isEmpty,
        );
        expect(await _handleFiles(databaseName), hasLength(_filesOf(1)));
      },
    );

    test(
      'a backend disposed while its handle is held: the next sweep keeps the '
      'handle file, and the handle removes it when disposed',
      () async {
        const databaseName = 'cellar_blob_dispose_releases';
        final dying = IndexedDbBackend(databaseName: databaseName);
        final handle = await dying.capabilities.materializer!.materializeStream(
          Stream.value(Uint8List.fromList([1, 2, 3])),
          key: 'k',
        );
        expect(await _handleFiles(databaseName), hasLength(_filesOf(1)));

        await dying.dispose();
        final survivor = IndexedDbBackend(databaseName: databaseName);
        addTearDown(survivor.dispose);
        await survivor.capabilities.leftovers!.sweep();
        expect(await _handleFiles(databaseName), hasLength(_filesOf(1)));

        await handle.dispose();
        expect(await _handleFiles(databaseName), isEmpty);
      },
    );

    test(
      'without files a handle is a Blob, and the notice is told once',
      () async {
        const databaseName = 'cellar_blob_fallback';
        final notices = <String>[];
        final backend = IndexedDbBackend(
          databaseName: databaseName,
          onNotice: (notice) => notices.add(notice.message),
        );
        addTearDown(backend.dispose);
        final data = Uint8List.fromList(
          List<int>.generate(100000, (i) => i & 0xFF),
        );

        web_backend.indexedDbBackendPutHandlesInBlobs(inBlobs: true);
        final MaterializedObject first;
        final MaterializedObject second;
        try {
          first = await backend.capabilities.materializer!.materializeStream(
            Stream.value(data),
            key: 'k',
          );
          second = await backend.capabilities.materializer!.materializeStream(
            Stream.value(data),
            key: 'k',
          );
        } finally {
          web_backend.indexedDbBackendPutHandlesInBlobs(inBlobs: false);
        }
        expect(first.uri.scheme, 'blob');
        expect(first.isSnapshot, isTrue);
        expect(await _bytesOf(first), data);
        expect(await _handleFiles(databaseName), isEmpty);
        expect(notices, hasLength(1));

        await first.dispose();
        await expectLater(_fetch(first), throwsA(anything));
        expect(await _bytesOf(second), data);
        await second.dispose();
      },
    );

    test('a notice of Blob handles that throws goes to the zone once, and the '
        'handle is handed out', () async {
      web_backend.indexedDbBackendPutHandlesInBlobs(inBlobs: true);
      addTearDown(
        () => web_backend.indexedDbBackendPutHandlesInBlobs(inBlobs: false),
      );
      final heard = await heardByZone(() async {
        final backend = IndexedDbBackend(
          databaseName: 'cellar_blob_notice_throws',
          onNotice: (notice) => throw StateError(notice.message),
        );
        addTearDown(backend.dispose);
        final handle = await backend.capabilities.materializer!
            .materializeStream(
              Stream.value(Uint8List.fromList([1, 2, 3])),
              key: 'k',
            );
        expect(handle.uri.scheme, 'blob');
        expect(await _bytesOf(handle), [1, 2, 3]);
        await handle.dispose();
      });
      expect(heard, [
        isA<StateError>().having(
          (error) => error.message,
          'message',
          contains('Blob in memory'),
        ),
      ]);
    });

    test('an encrypted object leaves no plaintext record while its handle is '
        'held', () async {
      const databaseName = 'cellar_blob_encrypted';
      final inner = IndexedDbBackend(databaseName: databaseName);
      addTearDown(inner.dispose);
      final backend = encryptedOver(inner);
      final data = Uint8List.fromList(
        List<int>.generate(1000, (i) => i & 0xFF),
      );
      await backend.write('secret', data);

      final handle = await backend.capabilities.materializer!.materialize(
        'secret',
        decrypt: true,
        privateCopy: true,
      );
      addTearDown(handle.dispose);
      final keys = await _recordKeys(databaseName);
      expect(keys.where((k) => k.contains(decryptTempMarker)), isEmpty);
      expect(await _bytesOf(handle), data);
    });

    test('materializeStream gives a handle of the stream\'s bytes that no '
        'object operation sees, and release revokes it', () async {
      const databaseName = 'cellar_blob_bytes';
      final backend = IndexedDbBackend(databaseName: databaseName);
      addTearDown(backend.dispose);
      final data = Uint8List.fromList(List<int>.generate(700, (i) => i & 0xFF));

      final handle = await backend.capabilities.materializer!.materializeStream(
        Stream.fromIterable([data.sublist(0, 300), data.sublist(300)]),
        key: 'made',
      );
      expect(handle.key, 'made');
      expect(await _bytesOf(handle), data);
      expect(await backend.exists('made'), isFalse);
      expect(
        (await _recordKeys(databaseName)).where((k) => k == 'made'),
        isEmpty,
      );

      final url = (handle as MaterializedUri).uri.toString();
      await handle.dispose();
      await expectLater(web.window.fetch(url.toJS).toDart, throwsA(anything));
    });

    test('release revokes the Blob URL', () async {
      final backend = IndexedDbBackend(databaseName: 'cellar_blob_revoke');
      addTearDown(backend.dispose);
      await backend.write('k', Uint8List.fromList([1, 2, 3]));

      final handle = await backend.capabilities.materializer!.materialize('k');
      await handle.dispose();

      // A revoked object URL fails to fetch.
      await expectLater(
        web.window.fetch(handle.uri.toString().toJS).toDart,
        throwsA(anything),
      );
    });

    test('a part the record names and the store lost is corruption', () async {
      const databaseName = 'cellar_blob_lost_chunk';
      final backend = IndexedDbBackend(databaseName: databaseName);
      addTearDown(backend.dispose);
      await backend.write(
        'media/clip',
        Uint8List.fromList(List<int>.generate(200 * 1024, (i) => i & 0xFF)),
      );
      final record = (await rawObjectRecord(databaseName, 'media/clip'))!;
      final generation = record['generation']! as String;
      final partCount = (record['partCount']! as num).toInt();
      await rawDeletePart(
        databaseName,
        'media/clip',
        generation,
        partCount - 1,
      );

      await expectLater(
        backend.read('media/clip'),
        throwsA(
          isA<CorruptedObjectError>().having((e) => e.key, 'key', 'media/clip'),
        ),
      );
      await expectLater(
        backend.capabilities.materializer!.materialize('media/clip'),
        throwsA(
          isA<CorruptedObjectError>().having((e) => e.key, 'key', 'media/clip'),
        ),
      );
    });
  });
}

Future<bool> _blobUrlSupportsRange() async {
  final url = web.URL.createObjectURL(
    web.Blob(
      [
        Uint8List.fromList([1, 2, 3]).toJS,
      ].toJS,
    ),
  );
  try {
    final response = await web.window
        .fetch(
          url.toJS,
          web.RequestInit(headers: web.Headers()..append('Range', 'bytes=1-1')),
        )
        .toDart;
    final body = (await response.arrayBuffer().toDart).toDart.asUint8List();
    return response.status == 206 && body.length == 1 && body[0] == 2;
  } finally {
    web.URL.revokeObjectURL(url);
  }
}

/// Whether `navigator.storage.estimate` is available, without naming the user
/// agent: Safari 15.4 has `navigator.storage` but no `estimate`.
bool _hasStorageEstimate() {
  final navigator = globalContext.getProperty<JSAny?>('navigator'.toJS);
  if (navigator.isUndefinedOrNull) return false;
  final storage = (navigator! as JSObject).getProperty<JSAny?>('storage'.toJS);
  if (storage.isUndefinedOrNull) return false;
  return (storage! as JSObject).has('estimate');
}

Future<bool> _headroomFits(int needed) async {
  final estimate = await web.window.navigator.storage.estimate().toDart;
  return estimate.quota - estimate.usage >= needed;
}

/// The full-store outcome of the 600 MiB write: nothing of the object was
/// left behind, and the store still takes, reads and deletes an object.
Future<void> _expectFullStore(IndexedDbBackend backend) async {
  expect(await backend.exists('media/large'), isFalse);
  expect(await _recordKeys('cellar_blob_large'), isEmpty);
  expect(await rawPartRows('cellar_blob_large'), isEmpty);
  await backend.write('media/after', Uint8List.fromList([1, 2, 3]));
  expect(await backend.read('media/after'), Uint8List.fromList([1, 2, 3]));
  await backend.delete('media/after');
}

/// The success outcome of the 600 MiB write: the URL streams every byte and
/// ends with the tail the object was written with.
Future<void> _expectStoredAndReadable(
  IndexedDbBackend backend,
  int total,
  Uint8List expectedTail,
) async {
  final handle = await backend.capabilities.materializer!.materialize(
    'media/large',
  );
  try {
    // Firefox 126.0 leaves Range on a 600 MiB Blob URL unanswered; a plain fetch answers.
    final response = await web.window.fetch(handle.uri.toString().toJS).toDart;
    expect(response.status, 200);
    final reader =
        response.body!.getReader() as web.ReadableStreamDefaultReader;
    var count = 0;
    final last = <int>[];
    while (true) {
      final result = await reader.read().toDart;
      if (result.done) break;
      final chunk = (result.value! as JSUint8Array).toDart;
      count += chunk.length;
      last.addAll(
        chunk.length <= 16 ? chunk : chunk.sublist(chunk.length - 16),
      );
      if (last.length > 16) {
        last.removeRange(0, last.length - 16);
      }
    }
    expect(count, total);
    expect(last, equals(expectedTail));
  } finally {
    await handle.dispose();
    await backend.delete('media/large');
  }
}

Future<web.Response> _fetch(MaterializedObject handle) =>
    web.window.fetch(handle.uri.toString().toJS).toDart;

Future<Uint8List> _bytesOf(MaterializedObject handle) async {
  final response = await _fetch(handle);
  return (await response.arrayBuffer().toDart).toDart.asUint8List();
}

/// The names an iterator-bearing directory handle lists.
Future<List<String>> _namesOf(web.FileSystemDirectoryHandle dir) async {
  final names = <String>[];
  final iterator = dir.callMethod<JSObject>('keys'.toJS);
  while (true) {
    final step = await iterator
        .callMethod<JSPromise<JSObject>>('next'.toJS)
        .toDart;
    if (step.getProperty<JSBoolean>('done'.toJS).toDart) break;
    names.add(step.getProperty<JSString>('value'.toJS).toDart);
  }
  return names;
}

/// The folder `cellar-handles/d-<databaseName>` of the origin private file system,
/// or null when there is none.
Future<web.FileSystemDirectoryHandle?> _handlesOf(String databaseName) async {
  try {
    final root = await web.window.navigator.storage.getDirectory().toDart;
    final handles = await root.getDirectoryHandle('cellar-handles').toDart;
    return await handles
        .getDirectoryHandle('d-${Uri.encodeComponent(databaseName)}')
        .toDart;
  } catch (_) {
    return null;
  }
}

/// Whether this page can write a file of the origin private file system
/// (`createWritable`), which Safari has from 26. Without it a handle is a Blob
/// in memory and no file is made.
bool _writesFiles() => web_backend.indexedDbBackendCanCreateWritable();

/// The files [handles] live handles hold: one each where the page writes
/// files, none where a handle is a Blob in memory.
int _filesOf(int handles) => _writesFiles() ? handles : 0;

/// Every file under `cellar-handles/d-<databaseName>/`, as `<instance>/<name>`.
Future<List<String>> _handleFiles(String databaseName) async {
  final database = await _handlesOf(databaseName);
  if (database == null) return [];
  final files = <String>[];
  for (final instance in await _namesOf(database)) {
    final folder = await database.getDirectoryHandle(instance).toDart;
    for (final name in await _namesOf(folder)) {
      files.add('$instance/$name');
    }
  }
  return files;
}

/// Puts a folder of the instance [instance] with one file under
/// `cellar-handles/d-<databaseName>/`, as a backend object that died leaves it.
Future<void> _plantInstance(String databaseName, String instance) async {
  var dir = await web.window.navigator.storage.getDirectory().toDart;
  for (final name in [
    'cellar-handles',
    'd-${Uri.encodeComponent(databaseName)}',
    instance,
  ]) {
    dir = await dir
        .getDirectoryHandle(
          name,
          web.FileSystemGetDirectoryOptions(create: true),
        )
        .toDart;
  }
  final file = await dir
      .getFileHandle('0', web.FileSystemGetFileOptions(create: true))
      .toDart;
  // The file is there once its handle is made; its content is written only
  // where the page can write one.
  if (!_writesFiles()) return;
  final writable = await file.createWritable().toDart;
  await writable.write(Uint8List.fromList([1]).toJS).toDart;
  await writable.close().toDart;
}

/// Every record key of the object store of the bucket database [databaseName].
Future<List<String>> _recordKeys(String databaseName) =>
    rawObjectKeys(databaseName);
