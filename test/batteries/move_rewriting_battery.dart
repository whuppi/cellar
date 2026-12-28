/// The move that gives the destination other metadata than the source's: the
/// laws every store with a [MetadataRewritingMover] keeps. Platform-blind; a
/// store's runner registers it with a function that makes a fresh backend.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/src/contract/capabilities/object_mover.dart'
    show MetadataRewritingMover;
import 'package:test/test.dart';

import '../harness/bytes_by.dart';
import '../harness/timeouts.dart';

const String _seal = 'cellar.enc.seal';
final DateTime _aged = DateTime.utc(2021, 3, 4, 5, 6, 7);

Uint8List _bytes(int length, int salt) =>
    bytesBy(length, (i) => (i * 7 + salt) % 251);

/// Metadata with [value] in place of the seal entry.
Map<String, String> Function(Map<String, String>) _resealed(String value) =>
    (metadata) => {...metadata, _seal: value};

/// The laws of `moveRewritingMetadata`, over the backends [create] makes.
void runMoveRewritingBattery(
  String label,
  FutureOr<StorageBackend> Function() create,
) {
  group('a move that rewrites metadata — $label', () {
    late StorageBackend backend;
    late List<StoredBytesReport> reports;
    final body = _bytes(3000, 1);

    MetadataRewritingMover mover() =>
        backend.capabilities.mover! as MetadataRewritingMover;

    setUp(() async {
      backend = await create();
      addTearDown(backend.dispose);
      await backend.write(
        'a/source',
        body,
        WriteOptions(
          contentType: 'c/t',
          metadata: const {'m': '1', _seal: 'one'},
          agedFrom: _aged,
        ),
      );
      reports = [];
      backend.capabilities.storedBytes?.listen(reports.add);
    });

    test('the destination holds what the rewrite answered, and the rest is '
        "the source's", () async {
      final before = (await backend.head('a/source'))!;
      Map<String, String>? given;

      await mover().moveRewritingMetadata('a/source', 'b/dest', (metadata) {
        given = Map.of(metadata);
        return _resealed('two')(metadata);
      });

      expect(given, {'m': '1', _seal: 'one'});
      final after = (await backend.head('b/dest'))!;
      expect(after.metadata, {'m': '1', _seal: 'two'});
      expect(after.contentType, 'c/t');
      expect(after.lastModified, before.lastModified);
      expect(after.agedFrom, before.agedFrom);
      expect(after.size, body.length);
      expect(await backend.read('b/dest'), body);
      expect(await backend.exists('a/source'), isFalse);
    }, timeout: t(20));

    test('a rewrite may take names away and answer none', () async {
      await mover().moveRewritingMetadata('a/source', 'b/dest', (_) => {});
      expect((await backend.head('b/dest'))!.metadata, isEmpty);
      expect(await backend.read('b/dest'), body);
    }, timeout: t(20));

    test('a rewrite that throws leaves both keys as they were, and the move '
        'then succeeds', () async {
      final other = _bytes(500, 2);
      await backend.write(
        'b/dest',
        other,
        const WriteOptions(metadata: {'m': 'other'}),
      );
      final source = (await backend.head('a/source'))!;
      final dest = (await backend.head('b/dest'))!;
      reports.clear();
      final thrown = _RewriteFailed();

      await expectLater(
        mover().moveRewritingMetadata(
          'a/source',
          'b/dest',
          (_) => throw thrown,
        ),
        throwsA(same(thrown)),
      );

      for (final (key, before, bytes) in [
        ('a/source', source, body),
        ('b/dest', dest, other),
      ]) {
        final after = (await backend.head(key))!;
        expect(after.etag, before.etag, reason: 'the etag of $key');
        expect(after.metadata, before.metadata, reason: key);
        expect(await backend.read(key), bytes, reason: key);
      }
      _expectClosedUnchanged(reports);

      await mover().moveRewritingMetadata(
        'a/source',
        'b/dest',
        _resealed('two'),
      );
      expect((await backend.head('b/dest'))!.metadata, {
        'm': '1',
        _seal: 'two',
      });
      expect(await backend.exists('a/source'), isFalse);
    }, timeout: t(20));

    test(
      'the rewrite sees metadata that was changed before the move',
      () async {
        await backend.replaceMetadata('a/source', metadata: {_seal: 'changed'});
        Map<String, String>? given;
        await mover().moveRewritingMetadata('a/source', 'b/dest', (metadata) {
          given = Map.of(metadata);
          return metadata;
        });
        expect(given, {_seal: 'changed'});
        expect((await backend.head('b/dest'))!.metadata, {_seal: 'changed'});
      },
      timeout: t(20),
    );

    test('a destination that held an object is replaced whole', () async {
      await backend.write(
        'b/dest',
        _bytes(5000, 3),
        const WriteOptions(contentType: 'o/t', metadata: {'other': 'x'}),
      );
      await mover().moveRewritingMetadata(
        'a/source',
        'b/dest',
        _resealed('two'),
      );
      final after = (await backend.head('b/dest'))!;
      expect(after.metadata, {'m': '1', _seal: 'two'});
      expect(after.contentType, 'c/t');
      expect(await backend.read('b/dest'), body);
      expect(await backend.exists('a/source'), isFalse);
    }, timeout: t(20));

    test('a source that is not there is an ObjectNotFoundError, and nothing is '
        'rewritten', () async {
      var asked = 0;
      await expectLater(
        mover().moveRewritingMetadata('a/none', 'b/dest', (metadata) {
          asked++;
          return metadata;
        }),
        throwsA(
          isA<ObjectNotFoundError>().having((e) => e.key, 'key', 'a/none'),
        ),
      );
      expect(asked, 0);
      expect(await backend.exists('b/dest'), isFalse);
    }, timeout: t(20));

    test('a plain move keeps the metadata as it is', () async {
      await backend.capabilities.mover!.move('a/source', 'b/dest');
      final after = (await backend.head('b/dest'))!;
      expect(after.metadata, {'m': '1', _seal: 'one'});
      expect(after.agedFrom, _aged);
      expect(await backend.read('b/dest'), body);
    }, timeout: t(20));
  });
}

final class _RewriteFailed implements Exception {}

/// Every notice of a change was closed, and none with a change.
void _expectClosedUnchanged(List<StoredBytesReport> reports) {
  final open = <String>[];
  for (final report in reports) {
    switch (report) {
      case StoredBytesChanging(:final key):
        open.add(key);
      case StoredBytesChanged(:final key, :final before, :final after):
        expect(after, before, reason: 'the report of $key');
        open.remove(key);
      case StoredBytesUnknown():
        fail('a move that changed nothing said that it does not know');
    }
  }
  expect(open, isEmpty, reason: 'notices left open');
}
