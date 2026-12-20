/// The line (G3): for every store any release wrote, after
/// any upgrade, any drain and any crash, the set of keys is the same, each body
/// has the same bytes, each content type and each metadata map is equal. Every
/// fixture battery compares against the store through [expectStoreLine].
library;

import 'package:cellar/backend.dart';
import 'package:test/test.dart';

import '../fixtures/stores/indexed_db/format_1/at_1.0.0/sha256.dart';

/// One object of a fixture store, as the release that wrote it left it.
final class ExpectedObject {
  const ExpectedObject({
    required this.key,
    required this.size,
    required this.sha256,
    required this.contentType,
    required this.metadata,
    this.lastModified,
    this.etag,
  });

  final String key;
  final int size;
  final String sha256;
  final String? contentType;
  final Map<String, String> metadata;

  /// The date in milliseconds since the epoch, when the fixture lists one.
  final int? lastModified;

  /// The etag the writing release gave it, when the fixture lists one.
  final String? etag;
}

/// Checks [backend], opened over a store a fixture laid down, against the line:
/// the same set of keys, each body the same bytes, each content type and each
/// metadata map equal, and the fixture's date and etag when it lists them.
Future<void> expectStoreLine(
  StorageBackend backend,
  List<ExpectedObject> expected,
) async {
  final listed = [await for (final entry in backend.walk('')) entry.key]
    ..sort();
  final keys = [for (final obj in expected) obj.key]..sort();
  expect(listed, keys, reason: 'the set of keys');
  for (final obj in expected) {
    await expectObjectLine(backend, obj);
  }
}

/// Checks one object of a fixture store against the line.
Future<void> expectObjectLine(
  StorageBackend backend,
  ExpectedObject obj,
) async {
  final info = (await backend.head(obj.key))!;
  expect(info.size, obj.size, reason: '${obj.key} size');
  expect(info.contentType, obj.contentType, reason: '${obj.key} contentType');
  expect(info.metadata, obj.metadata, reason: '${obj.key} metadata');
  final lastModified = obj.lastModified;
  if (lastModified != null) {
    expect(
      info.lastModified.millisecondsSinceEpoch,
      lastModified,
      reason: '${obj.key} lastModified',
    );
  }
  final etag = obj.etag;
  if (etag != null) {
    expect(info.etag, etag, reason: '${obj.key} etag');
  }
  final bytes = await backend.read(obj.key);
  expect(bytes.length, obj.size, reason: '${obj.key} read length');
  expect(sha256Hex(bytes), obj.sha256, reason: '${obj.key} read bytes');
}
