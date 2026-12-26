import 'package:cellar/backend.dart';

/// A store of an application's own that keeps no etags and checks no
/// conditions. Its mover, unless it is made without one, cannot rewrite a
/// record.
final class NoEtagsBackend extends ForwardingBackend implements ObjectMover {
  NoEtagsBackend(super.inner, {this.moves = true});

  /// Whether it offers a mover.
  final bool moves;

  /// Runs after each head has read its object, and before it answers.
  Future<void> Function()? afterHead;

  /// Runs once, before the next streamed read of a body.
  Future<void> Function()? beforeBody;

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
    materializer: null,
    persistence: null,
    leftovers: null,
    ageStamps: null,
    clearer: null,
    keyLocks: null,
    storeAccess: null,
  );

  @override
  Future<void> move(String sourceKey, String destKey) =>
      inner.capabilities.mover!.move(sourceKey, destKey);

  @override
  Future<ObjectInfo?> head(String key) async {
    final info = await super.head(key);
    await afterHead?.call();
    if (info == null) return null;
    return ObjectInfo(
      key: info.key,
      size: info.size,
      storedBytes: info.storedBytes,
      lastModified: info.lastModified,
      encrypted: info.encrypted,
      contentType: info.contentType,
      metadata: info.metadata,
      agedFrom: info.agedFrom,
    );
  }

  @override
  Stream<List<int>> readStream(String key) async* {
    final act = beforeBody;
    beforeBody = null;
    await act?.call();
    yield* super.readStream(key);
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
