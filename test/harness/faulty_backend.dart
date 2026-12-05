import 'dart:typed_data';

import 'package:cellar/cellar_lowlevel.dart';

import 'forwarding_backend.dart';

/// A [ForwardingBackend] that fails on purpose and lets a test act at a
/// chosen moment, to prove what a layer above leaves behind.
class FaultyBackend extends ForwardingBackend {
  FaultyBackend(super.inner);

  int _writes = 0;
  int _deletes = 0;
  int _reads = 0;
  int? _failWriteAt;
  int? _failDeleteAt;
  int? _failReadAt;
  bool _failUpdateMetadata = false;

  /// Every prefix a [deletePrefix] call was made with.
  final List<String> deletedPrefixes = [];

  /// Runs once, right after the next `head` of a manifest record returns and
  /// before the caller sees its result: another operation can complete in
  /// the gap between a read and the write that depends on it.
  Future<void> Function()? afterManifestHead;

  /// Fails the [n]th [write] or [writeStream] from now on (1 is the next
  /// one) with a [WriteError] that stores nothing.
  void failWriteAt(int n) {
    _writes = 0;
    _failWriteAt = n;
  }

  /// Fails the [n]th [delete] or [deletePrefix] from now on (1 is the next
  /// one) with a [WriteError] that removes nothing.
  void failDeleteAt(int n) {
    _deletes = 0;
    _failDeleteAt = n;
  }

  /// Fails the [n]th [read] from now on (1 is the next one) with a
  /// [ReadError].
  void failReadAt(int n) {
    _reads = 0;
    _failReadAt = n;
  }

  /// Fails the next [updateMetadata] with a [WriteError] that changes
  /// nothing.
  void failUpdateMetadata() {
    _failUpdateMetadata = true;
  }

  /// Stops failing.
  void heal() {
    _failWriteAt = null;
    _failDeleteAt = null;
    _failReadAt = null;
    _failUpdateMetadata = false;
  }

  /// Whether the armed failure has fired.
  bool get failed =>
      (_failWriteAt != null && _writes >= _failWriteAt!) ||
      (_failDeleteAt != null && _deletes >= _failDeleteAt!) ||
      (_failReadAt != null && _reads >= _failReadAt!);

  @override
  Future<Uint8List> read(String key) async {
    _reads++;
    if (_reads == _failReadAt) throw ReadError(key, cause: 'injected');
    return inner.read(key);
  }

  @override
  Future<void> updateMetadata(
    String key, {
    String? contentType,
    Map<String, String> metadata = const {},
  }) async {
    if (_failUpdateMetadata) {
      _failUpdateMetadata = false;
      throw WriteError(key, cause: 'injected');
    }
    await inner.updateMetadata(
      key,
      contentType: contentType,
      metadata: metadata,
    );
  }

  @override
  Future<void> write(
    String key,
    Uint8List bytes, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    _writes++;
    if (_writes == _failWriteAt) throw WriteError(key, cause: 'injected');
    await inner.write(key, bytes, options);
  }

  @override
  Future<void> writeStream(
    String key,
    Stream<List<int>> byteStream, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    _writes++;
    if (_writes == _failWriteAt) throw WriteError(key, cause: 'injected');
    await inner.writeStream(key, byteStream, options);
  }

  @override
  Future<void> delete(String key) async {
    _deletes++;
    if (_deletes == _failDeleteAt) throw WriteError(key, cause: 'injected');
    await inner.delete(key);
  }

  @override
  Future<void> deletePrefix(String prefix) async {
    deletedPrefixes.add(prefix);
    _deletes++;
    if (_deletes == _failDeleteAt) throw WriteError(prefix, cause: 'injected');
    await inner.deletePrefix(prefix);
  }

  @override
  Future<ObjectInfo?> head(String key) async {
    final info = await inner.head(key);
    final hook = afterManifestHead;
    if (hook != null && key.endsWith(ChunkedBackend.manifestSuffix)) {
      afterManifestHead = null;
      await hook();
    }
    return info;
  }
}
