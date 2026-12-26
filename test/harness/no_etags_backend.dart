import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/src/rules/key_validation.dart' show isStateKey;

/// A store of an application's own that keeps no etags and checks no
/// conditions. Its mover, unless it is made without one, cannot rewrite a
/// record.
final class NoEtagsBackend extends ForwardingBackend implements ObjectMover {
  NoEtagsBackend(super.inner, {this.moves = true, this.materializer});

  /// The materializer it offers.
  final ObjectMaterializer? materializer;

  /// Whether it offers a mover.
  final bool moves;

  /// Runs after each head has read its object, and before it answers.
  Future<void> Function()? afterHead;

  /// Runs once, before the next streamed read of a body.
  Future<void> Function()? beforeBody;

  /// Runs before and after each read of bytes of an object, whole, streamed or
  /// a range.
  Future<void> Function({required bool before})? aroundBytes;

  Future<T> _bytesOf<T>(String key, Future<T> Function() read) async {
    if (isStateKey(key)) return read();
    await aroundBytes?.call(before: true);
    final answer = await read();
    await aroundBytes?.call(before: false);
    return answer;
  }

  @override
  Future<Uint8List> read(String key) => _bytesOf(key, () => super.read(key));

  @override
  Future<Uint8List> readRange(
    String key, {
    required int start,
    required int length,
  }) => _bytesOf(key, () => super.readRange(key, start: start, length: length));

  /// Runs once, after the next streamed write or copy.
  Future<void> Function()? afterWrite;

  Future<void> _written() async {
    final act = afterWrite;
    afterWrite = null;
    await act?.call();
  }

  @override
  BackendCapabilities get capabilities => BackendCapabilities(
    volumes: null,
    mover: moves ? this : null,
    storedBytes: null,
    conditions: false,
    encryption: inner.capabilities.encryption,
    otherWriters: null,
    verifier: null,
    materializer: materializer,
    persistence: null,
    leftovers: null,
    ageStamps: null,
    clearer: null,
    keyLocks: null,
    storeAccess: null,
  );

  /// Runs once, before the next change of the store's own mover.
  Future<void> Function()? beforeMove;

  @override
  Future<void> move(String sourceKey, String destKey) async {
    final act = beforeMove;
    beforeMove = null;
    await act?.call();
    return inner.capabilities.mover!.move(sourceKey, destKey);
  }

  @override
  Future<ObjectInfo?> head(String key) async {
    final info = await super.head(key);
    await afterHead?.call();
    return info == null ? null : _bare(info);
  }

  static ObjectInfo _bare(ObjectInfo info) => ObjectInfo(
    key: info.key,
    size: info.size,
    storedBytes: info.storedBytes,
    lastModified: info.lastModified,
    encrypted: info.encrypted,
    contentType: info.contentType,
    metadata: info.metadata,
    agedFrom: info.agedFrom,
  );

  static ObjectEntry _bareEntry(ObjectEntry entry) => ObjectEntry(
    key: entry.key,
    storedBytes: entry.storedBytes,
    lastModified: entry.lastModified,
    info: switch (entry.info) {
      final info? => _bare(info),
      null => null,
    },
  );

  @override
  Stream<ObjectEntry> walk(String prefix, {bool withInfo = false}) =>
      super.walk(prefix, withInfo: withInfo).map(_bareEntry);

  @override
  Future<ListPage> listPage(
    String prefix, {
    String? cursor,
    required int limit,
    bool withInfo = false,
  }) async {
    final page = await super.listPage(
      prefix,
      cursor: cursor,
      limit: limit,
      withInfo: withInfo,
    );
    return ListPage(
      entries: page.entries.map(_bareEntry).toList(),
      cursor: page.cursor,
    );
  }

  @override
  Stream<List<int>> readStream(String key) async* {
    final act = beforeBody;
    beforeBody = null;
    await act?.call();
    await aroundBytes?.call(before: true);
    yield* super.readStream(key);
    await aroundBytes?.call(before: false);
  }

  @override
  Future<void> writeStream(
    String key,
    Stream<List<int>> byteStream, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    await super.writeStream(key, byteStream, options);
    await _written();
  }

  @override
  Future<void> copy(String sourceKey, String destKey) async {
    await super.copy(sourceKey, destKey);
    await _written();
  }
}
