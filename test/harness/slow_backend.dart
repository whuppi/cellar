import 'dart:typed_data';

import 'package:cellar/cellar_lowlevel.dart';

import 'in_memory_backend.dart';

/// A backend whose `write`, `delete` and `replaceMetadata` complete a few
/// event-loop turns after the inner call has completed, as a store does that
/// keeps working after its record is visible. A layer above it that reports
/// when its call returns reports later than a listing can show the change.
///
/// [inGap] runs once, in the gap of the next call on a chunk layer's manifest
/// record, after the record is visible and before the call returns.
final class SlowBackend extends ForwardingBackend {
  /// A slow view of [inner]; [turns] says how many event-loop turns a call
  /// waits after its inner call, asked once per call.
  SlowBackend(InMemoryBackend super.inner, {this.turns = _three});

  static int _three() => 3;

  /// The turns the next call waits.
  int Function() turns;

  /// Runs once in the gap of the next manifest record call.
  Future<void> Function()? inGap;

  Future<void> _gap(String key) async {
    final hook = key.endsWith(ChunkedBackend.manifestSuffix) ? inGap : null;
    if (hook != null) {
      inGap = null;
      await hook();
    }
    for (var i = 0, n = turns(); i < n; i++) {
      await Future<void>.delayed(Duration.zero);
    }
  }

  @override
  Future<void> write(
    String key,
    Uint8List bytes, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    await inner.write(key, bytes, options);
    await _gap(key);
  }

  @override
  Future<void> delete(String key, {String? ifMatch}) async {
    await inner.delete(key, ifMatch: ifMatch);
    await _gap(key);
  }

  @override
  Future<void> replaceMetadata(
    String key, {
    String? contentType,
    Map<String, String> metadata = const {},
    String? ifMatch,
  }) async {
    await inner.replaceMetadata(
      key,
      contentType: contentType,
      metadata: metadata,
      ifMatch: ifMatch,
    );
    await _gap(key);
  }
}
