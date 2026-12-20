/// The listing of a bucket is one walk: `list` is the walk with information,
/// collected, and a listing asks for no page. Runs on every platform over the
/// in-memory backend.
library;

import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:test/test.dart';

import '../harness/in_memory_backend.dart';

/// A backend that counts the walks its listings make and the listing pages
/// they ask for: a listing is one walk, and no page.
final class _WalkCountingBackend extends ForwardingBackend {
  _WalkCountingBackend(super.inner);

  int walks = 0;
  int pages = 0;

  @override
  Stream<ObjectEntry> walk(String prefix, {bool withInfo = false}) {
    walks++;
    return super.walk(prefix, withInfo: withInfo);
  }

  @override
  Future<ListPage> listPage(
    String prefix, {
    String? cursor,
    required int limit,
    bool withInfo = false,
  }) {
    pages++;
    return super.listPage(
      prefix,
      cursor: cursor,
      limit: limit,
      withInfo: withInfo,
    );
  }
}

/// A backend that counts the calls to `head`.
final class _HeadCountingBackend extends ForwardingBackend {
  _HeadCountingBackend(super.inner);

  int heads = 0;

  @override
  Future<ObjectInfo?> head(String key) {
    heads++;
    return super.head(key);
  }
}

void runListContractBattery() {
  group('list leaves the contract: a listing is one walk', () {
    late InMemoryBackend memory;

    setUp(() async {
      memory = InMemoryBackend();
      for (var i = 0; i < 5; i++) {
        await memory.write('p/$i', Uint8List(3));
      }
    });

    test('a scope lists through one walk with information', () async {
      final backend = _WalkCountingBackend(memory);
      final scope = StorageScope(backend);
      final keys = [for (final info in await scope.list('p/')) info.key]
        ..sort();
      expect(keys, ['p/0', 'p/1', 'p/2', 'p/3', 'p/4']);
      expect(backend.walks, 1);
      expect(backend.pages, 0, reason: 'a listing asks for no page');
    });

    test('a scope listing of 2,500 objects is one walk, and no page', () async {
      final backend = _WalkCountingBackend(InMemoryBackend());
      for (var i = 0; i < 2500; i++) {
        await backend.write('q/$i', Uint8List(1));
      }
      backend.walks = 0;
      final infos = await StorageScope(backend).list('q/');
      expect(infos, hasLength(2500));
      expect(backend.walks, 1);
      expect(backend.pages, 0);
    });

    test('a listing with metadata calls head for no object', () async {
      final backend = _HeadCountingBackend(memory);
      final infos = await StorageScope(backend).list('p/');
      expect(infos.map((info) => info.key).toSet(), hasLength(5));
      expect(
        backend.heads,
        0,
        reason: 'the walk carries each object\'s information',
      );
    });

    test(
      'a walk one object a page returns every object once, as list does',
      () async {
        final scope = StorageScope(memory);
        final walked = <String>[];
        String? cursor;
        do {
          final page = await scope.listPage('p/', cursor: cursor, limit: 1);
          walked.addAll([for (final entry in page.entries) entry.key]);
          cursor = page.cursor;
        } while (cursor != null);
        final listed = [for (final info in await scope.list('p/')) info.key];
        expect(walked..sort(), listed..sort());
        expect(walked.toSet(), hasLength(5));
      },
    );
  });
}
