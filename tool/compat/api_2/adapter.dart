/// Today's public API as a [CompatStore]. It imports `package:cellar/cellar.dart`
/// and nothing from `src/`, so it runs against the API a caller has.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/cellar.dart';

import '../core/compat_store.dart';

/// A [CompatStore] over an open [Cellar], whose one bucket is the store. A read
/// of a missing key answers null, as the interface says; the other ops are the
/// facade's own calls, so their errors reach the driver under their own names.
final class CellarCompatStore implements CompatStore {
  /// A store over [_cellar], which must be open.
  CellarCompatStore(this._cellar);

  final Cellar _cellar;

  @override
  Future<void> write(
    String key,
    Uint8List bytes, {
    String? contentType,
    Map<String, String> metadata = const {},
  }) => _cellar.write(key, bytes, contentType: contentType, metadata: metadata);

  @override
  Future<void> writeStream(
    String key,
    Iterable<Uint8List> chunks, {
    String? contentType,
    Map<String, String> metadata = const {},
  }) => _cellar.writeStream(
    key,
    Stream<List<int>>.fromIterable(chunks),
    contentType: contentType,
    metadata: metadata,
  );

  @override
  Future<Uint8List?> read(String key) async {
    try {
      return await _cellar.read(key);
    } on ObjectNotFoundError {
      return null;
    }
  }

  @override
  Future<ObjectFacts?> head(String key) async {
    final info = await _cellar.head(key);
    if (info == null) return null;
    return (
      size: info.size,
      contentType: info.contentType,
      metadata: info.metadata,
    );
  }

  @override
  Future<void> delete(String key) => _cellar.delete(key);

  @override
  Future<void> copy(String from, String to) => _cellar.copy(from, to);

  @override
  Future<void> move(String from, String to) => _cellar.move(from, to);

  @override
  Future<void> replaceMetadata(
    String key, {
    String? contentType,
    required Map<String, String> metadata,
  }) => _cellar.replaceMetadata(
    key,
    contentType: contentType,
    metadata: metadata,
  );

  @override
  Future<List<String>> listKeys(String prefix) => _cellar.listKeys(prefix);

  @override
  Future<void> dispose() => _cellar.dispose();
}
