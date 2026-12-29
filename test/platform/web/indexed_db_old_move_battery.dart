/// How long the move of an object that 1.0.0 stored holds the page: the first
/// open after the upgrade moves every object that a user has.
library;

import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:cellar/src/backends/indexed_db/indexed_db_backend_web.dart'
    show IndexedDbBackend, indexedDbBackendSettled;
import 'package:test/test.dart';
import 'package:web/web.dart' as web;

import '../../../tool/compat/web/idb_io.dart' show deleteDatabases;
import '../../batteries/blocking_battery.dart';
import '../../harness/bytes_by.dart';
import '../../harness/timeouts.dart';
import 'indexed_db_helpers.dart';

/// Reads one record of [size] bytes, planted as 1.0.0 stored it, as the browser
/// hands it over.
Future<void> _recordOf(int size) async {
  const name = 'cellar_old_move_platform';
  if (!_planted) {
    await makeOldStore(name);
    await plantPlainOldRecord(name, 'a', bytesBy(size, (i) => i * 7 + 3));
    _planted = true;
  }
  final record = (await rawGet(name, 'files', 'a'.toJS))! as JSObject;
  final body = record.getProperty<JSUint8Array>('body'.toJS).toDart;
  if (body.length != size) throw StateError('another record');
}

bool _planted = false;

/// Makes one part of a store, 4 MiB in 64 pieces, a Blob and reads it back, which
/// the browser does in steps of its own.
Future<void> blobOfOnePart() async {
  final piece = Uint8List(64 * 1024).toJS;
  final blob = web.Blob(
    <web.BlobPart>[for (var i = 0; i < 64; i++) piece].toJS,
  );
  final bytes = await blob.arrayBuffer().toDart;
  if (bytes.toDart.lengthInBytes != 4 * 1024 * 1024) {
    throw StateError('another part');
  }
}

/// Registers the move under the law of the blocking battery, for both ways in
/// which 1.0.0 stored an object.
void runIndexedDbOldMoveBattery() {
  group('the move of a 1.0.0 object holds the isolate no longer for more '
      'data', () {
    for (final (kind, plant, large) in [
      // 1.0.0 kept the whole object in one record, which the browser hands over in
      // one step.
      ('one record', plantPlainOldRecord, 4 * 1024 * 1024),
      ('chunks', plantOldChunkedObject, 16 * 1024 * 1024),
    ]) {
      test(
        kind,
        () async {
          final name = 'cellar_old_move_${kind.replaceAll(' ', '_')}';
          await holdBytesLaw(
            'IndexedDbBackend, move of a 1.0.0 object, $kind',
            (size) async => () async {
              final backend = IndexedDbBackend(databaseName: name);
              await backend.exists('b');
              await indexedDbBackendSettled(backend);
              await backend.dispose();
            },
            large: large,
            platformStep: kind == 'one record'
                ? () async {
                    await _recordOf(large);
                    await blobOfOnePart();
                  }
                : blobOfOnePart,
            before: (size) async {
              await deleteDatabases([name]);
              await makeOldStore(name);
              await plant(name, 'a', bytesBy(size, (i) => i * 7 + 3));
            },
          );
          expect(await rawAllKeys(name, 'files'), isEmpty);
          expect(await rawObjectKeys(name), ['a']);
        },
        tags: blockingTag,
        timeout: t(60),
      );
    }
  });
}
