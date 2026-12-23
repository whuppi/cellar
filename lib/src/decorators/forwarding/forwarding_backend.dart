import 'dart:typed_data';

import 'package:cellar/src/contract/backend_capabilities.dart';
import 'package:cellar/src/contract/dispose_guard.dart';
import 'package:cellar/src/contract/list_page.dart';
import 'package:cellar/src/contract/object_info.dart';
import 'package:cellar/src/contract/storage_backend.dart';
import 'package:cellar/src/contract/write_options.dart';

/// A [StorageBackend] that forwards every call to [inner]: the base for a
/// decorator of your own.
///
/// Subclass it and override only the methods you change, to count, fail,
/// delay, record or transform; the rest of the contract is already
/// forwarded. A member you override calls [checkNotDisposed] first, as the
/// forwarded ones do. A decorator that changes which keys exist (hides one,
/// renames one) overrides `listPage` and renames each entry's `info` key too.
///
/// ## Capabilities
///
/// [capabilities] is [BackendCapabilities.none], whatever [inner] offers, but
/// for `conditions`, `leftovers`, `ageStamps` and `clearer`: a write, a delete
/// or a metadata change carries its condition to [inner] untouched, and every
/// `ObjectInfo` it returns keeps the etag [inner] gave it; the sweep removes
/// the leftovers of [inner], which this layer does not change; the age stamp
/// writes on [inner]'s record, which is the object's; and clearing goes to
/// [inner]'s own clear. A decorator that does not
/// understand any other capability must not offer it, since it may change
/// what the capability's caller relies on. Override [capabilities] to pass one
/// through, building
/// the value from `inner.capabilities` with the full constructor so that a
/// capability added to cellar later stops your decorator from compiling until
/// you decide. A decorator that changes what a condition would see (it hides
/// or renames keys, or rewrites the stored bytes) overrides [capabilities]
/// with `conditions: false` or handles the conditions itself.
///
/// `keyLocks` is null here even though this layer forwards the keys: a
/// subclass may rename keys, and a lock of a renamed key would exclude the
/// wrong object. A subclass that keeps the keys passes `keyLocks` through.
///
/// Handles are one of those capabilities: `materialize` is no method of
/// [StorageBackend], so a decorator whose objects keep the keys and bytes of
/// [inner] passes `materializer: inner.capabilities.materializer` through,
/// and every other decorator leaves it null.
///
/// ## Disposal
///
/// [dispose] never touches [inner]: the code that built the inner backend
/// disposes it, as with every decorator in cellar. It marks this wrapper
/// disposed, and from then on every forwarded member throws [StateError].
class ForwardingBackend with DisposeGuard implements StorageBackend {
  /// Forward every call to [inner].
  ForwardingBackend(this.inner);

  /// The backend every call is forwarded to.
  final StorageBackend inner;

  @override
  String get disposeLabel => 'ForwardingBackend';

  @override
  BackendCapabilities get capabilities => BackendCapabilities(
    volumes: null,
    mover: null,
    storedBytes: null,
    conditions: inner.capabilities.conditions,
    otherWriters: null,
    verifier: null,
    materializer: null,
    persistence: null,
    leftovers: inner.capabilities.leftovers,
    ageStamps: inner.capabilities.ageStamps,
    clearer: inner.capabilities.clearer,
    keyLocks: null,
    storeAccess: inner.capabilities.storeAccess,
  );

  @override
  Future<void> write(
    String key,
    Uint8List bytes, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    checkNotDisposed();
    return inner.write(key, bytes, options);
  }

  @override
  Future<void> writeStream(
    String key,
    Stream<List<int>> byteStream, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    checkNotDisposed();
    return inner.writeStream(key, byteStream, options);
  }

  @override
  Stream<List<int>> readStream(String key) {
    checkNotDisposed();
    return inner.readStream(key);
  }

  @override
  Future<Uint8List> read(String key) async {
    checkNotDisposed();
    return inner.read(key);
  }

  @override
  Future<Uint8List> readRange(
    String key, {
    required int start,
    required int length,
  }) async {
    checkNotDisposed();
    return inner.readRange(key, start: start, length: length);
  }

  @override
  Future<ObjectInfo?> head(String key) async {
    checkNotDisposed();
    return inner.head(key);
  }

  @override
  Future<bool> exists(String key) async {
    checkNotDisposed();
    return inner.exists(key);
  }

  @override
  Future<void> delete(String key, {String? ifMatch}) async {
    checkNotDisposed();
    return inner.delete(key, ifMatch: ifMatch);
  }

  @override
  Future<void> deletePrefix(String prefix) async {
    checkNotDisposed();
    return inner.deletePrefix(prefix);
  }

  @override
  Stream<ObjectEntry> walk(String prefix, {bool withInfo = false}) {
    checkNotDisposed();
    return inner.walk(prefix, withInfo: withInfo);
  }

  @override
  Future<ListPage> listPage(
    String prefix, {
    String? cursor,
    required int limit,
    bool withInfo = false,
  }) async {
    checkNotDisposed();
    return inner.listPage(
      prefix,
      cursor: cursor,
      limit: limit,
      withInfo: withInfo,
    );
  }

  @override
  Future<void> copy(String sourceKey, String destKey) async {
    checkNotDisposed();
    return inner.copy(sourceKey, destKey);
  }

  @override
  Future<void> replaceMetadata(
    String key, {
    String? contentType,
    Map<String, String> metadata = const {},
    String? ifMatch,
  }) async {
    checkNotDisposed();
    return inner.replaceMetadata(
      key,
      contentType: contentType,
      metadata: metadata,
      ifMatch: ifMatch,
    );
  }

  @override
  Future<void> dispose() async {
    markDisposed();
  }
}
