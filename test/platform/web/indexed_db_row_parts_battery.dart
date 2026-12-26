/// The IndexedDB object row's optional `partSize` and its `lease`: a row
/// with a part size reads its parts at that size, and a row whose `lease` is not
/// its `generation` is corrupted. The rows are rewritten by plain IndexedDB
/// calls, the way a later build would write them.
library;

import 'dart:js_interop';
import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:test/test.dart';

import '../../harness/timeouts.dart';
import 'indexed_db_helpers.dart';

var _databases = 0;

const _mebibyte = 1024 * 1024;

/// Writes [bytes] at [key] and then cuts its parts again into [partSize] bytes,
/// with a row that says so, as a later build may write it.
Future<void> _plantPartSize(
  IndexedDbBackend backend,
  String databaseName,
  String key,
  Uint8List bytes,
  int partSize,
) async {
  await backend.write(key, bytes);
  final record = (await rawObjectRecord(databaseName, key))!;
  final generation = record['generation']! as String;
  final written = await rawPartSizes(databaseName, key, generation);
  for (var i = 0; i < written.length; i++) {
    await rawDeletePart(databaseName, key, generation, i);
  }
  var count = 0;
  for (var start = 0; start < bytes.length; start += partSize) {
    await rawPutPart(
      databaseName,
      key,
      generation,
      count++,
      Uint8List.sublistView(bytes, start, min(start + partSize, bytes.length)),
    );
  }
  record['partSize'] = partSize;
  record['partCount'] = count;
  await rawPut(databaseName, 'objects', key.toJS, record.jsify()! as JSObject);
}

/// Registers the tests of a row's `partSize` and `lease`.
void registerIndexedDbRowPartsTests() {
  group('IndexedDB row: partSize and lease', () {
    test('a row with partSize 1 MiB and four 1 MiB parts reads whole and by '
        'range', () async {
      final name = 'cellar_row_partsize_${_databases++}';
      final bytes = Uint8List(4 * _mebibyte);
      for (var i = 0; i < bytes.length; i++) {
        bytes[i] = i % 251;
      }
      final backend = IndexedDbBackend(databaseName: name);
      addTearDown(backend.dispose);
      await backend.write('k', bytes);

      final record = (await rawObjectRecord(name, 'k'))!;
      final generation = record['generation']! as String;
      await rawDeletePart(name, 'k', generation, 0);
      for (var i = 0; i < 4; i++) {
        await rawPutPart(
          name,
          'k',
          generation,
          i,
          Uint8List.sublistView(bytes, i * _mebibyte, (i + 1) * _mebibyte),
        );
      }
      record['partSize'] = _mebibyte;
      record['partCount'] = 4;
      await rawPut(name, 'objects', 'k'.toJS, record.jsify() as JSObject);

      expect(await backend.read('k'), orderedEquals(bytes));
      expect(
        await backend.readRange('k', start: _mebibyte - 10, length: 20),
        orderedEquals(bytes.sublist(_mebibyte - 10, _mebibyte + 10)),
      );
    });

    for (final (what, partSize, size) in [
      ('smaller parts', _mebibyte, 6 * _mebibyte + 7),
      ('larger parts', 8 * _mebibyte, 9 * _mebibyte + 7),
      ('one part above the size this build cuts', 8 * _mebibyte, 5 * _mebibyte),
    ]) {
      test('a copy and a move of a row with $what read whole and by range, and '
          'the copy has parts of the size this build writes', () async {
        final name = 'cellar_row_partsize_copy_${_databases++}';
        final bytes = Uint8List(size);
        for (var i = 0; i < bytes.length; i++) {
          bytes[i] = i % 251;
        }
        final backend = IndexedDbBackend(databaseName: name, checksum: true);
        addTearDown(backend.dispose);
        await _plantPartSize(backend, name, 'k', bytes, partSize);

        await backend.copy('k', 'copied');
        await backend.capabilities.mover!.move('k', 'moved');

        for (final key in ['moved', 'copied']) {
          expect(await backend.read(key), orderedEquals(bytes), reason: key);
          for (final edge in [_mebibyte, 4 * _mebibyte, size - 10]) {
            expect(
              await backend.readRange(key, start: edge - 10, length: 20),
              orderedEquals(bytes.sublist(edge - 10, edge + 10)),
              reason: '$key at $edge',
            );
          }
          expect(
            await backend.capabilities.verifier!.verify(key),
            VerifyOutcome.verified,
            reason: key,
          );
        }
        final row = (await rawObjectRecord(name, 'copied'))!;
        expect(row, isNot(contains('partSize')));
        expect(
          await rawPartSizes(name, 'copied', row['generation']! as String),
          [
            for (var start = 0; start < size; start += 4 * _mebibyte)
              min(4 * _mebibyte, size - start),
          ],
        );
      }, timeout: t(30));
    }

    test('a full part stored as bytes, not a Blob, reads back whole', () async {
      final name = 'cellar_row_bytes_part_${_databases++}';
      final bytes = Uint8List(4 * _mebibyte);
      for (var i = 0; i < bytes.length; i++) {
        bytes[i] = i % 241;
      }
      final backend = IndexedDbBackend(databaseName: name);
      addTearDown(backend.dispose);
      await backend.write('k', bytes);

      final record = (await rawObjectRecord(name, 'k'))!;
      final generation = record['generation']! as String;
      await rawDeletePart(name, 'k', generation, 0);
      await rawPut(
        name,
        'parts',
        <JSAny>['k'.toJS, generation.toJS, 0.toJS].toJS,
        bytes.toJS,
      );

      expect(await backend.read('k'), orderedEquals(bytes));
    });

    test(
      'a row whose lease differs from its generation is corrupted',
      () async {
        final name = 'cellar_row_lease_${_databases++}';
        final backend = IndexedDbBackend(databaseName: name);
        addTearDown(backend.dispose);
        await backend.write('k', Uint8List.fromList([1, 2, 3]));

        final record = (await rawObjectRecord(name, 'k'))!;
        record['lease'] = 'not-the-generation';
        await rawPut(name, 'objects', 'k'.toJS, record.jsify() as JSObject);

        await expectLater(
          backend.read('k'),
          throwsA(isA<CorruptedObjectError>()),
        );
      },
    );
  });
}
