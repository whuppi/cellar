import 'dart:typed_data';

import 'package:cellar/backend.dart';

/// A store that replaces each object the first time [head] reads it. The
/// listing is taken before the read, so the entry describes the object as it
/// was and the information is of its replacement: the window a page's
/// information must close. The page and the walk are built here with
/// [fillInfo], so every head they make passes through this decorator.
class HeadReplacingBackend extends ForwardingBackend {
  HeadReplacingBackend(super.inner, this._replacement);

  final Uint8List Function(String key) _replacement;
  final _replaced = <String>{};

  @override
  Future<ObjectInfo?> head(String key) async {
    if (_replaced.add(key)) {
      await inner.write(key, _replacement(key));
    }
    return inner.head(key);
  }

  @override
  Future<ListPage> listPage(
    String prefix, {
    String? cursor,
    required int limit,
    bool withInfo = false,
  }) async {
    final page = await inner.listPage(prefix, cursor: cursor, limit: limit);
    return withInfo ? fillInfo(page, head) : page;
  }

  @override
  Stream<ObjectEntry> walk(String prefix, {bool withInfo = false}) async* {
    String? cursor;
    do {
      final page = await listPage(
        prefix,
        cursor: cursor,
        limit: 100,
        withInfo: withInfo,
      );
      for (final entry in page.entries) {
        yield entry;
      }
      cursor = page.cursor;
    } while (cursor != null);
  }
}
