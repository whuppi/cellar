import 'dart:typed_data';

import 'package:cellar/backend.dart';

/// A store that runs one callback after the answered call number `at` of one
/// method for one key. The answer is kept: the callback's change lands between
/// that answer and the caller's next step, which is how a test puts another
/// instance's write exactly in a window of one call.
final class CallbackStore extends ForwardingBackend {
  CallbackStore(super.inner);

  String? _method;
  String? _key;
  int _at = 0;
  int _seen = 0;
  Future<void> Function()? _callback;

  @override
  BackendCapabilities get capabilities => inner.capabilities;

  /// Arms the callback: it runs after the [at]-th answer of [method] for [key],
  /// counted from now, and then never again.
  void arm({
    required String method,
    required String key,
    required int at,
    required Future<void> Function() callback,
  }) {
    _method = method;
    _key = key;
    _at = at;
    _seen = 0;
    _callback = callback;
  }

  Future<void> _answered(String method, String key) async {
    if (_callback == null || method != _method || key != _key) return;
    _seen++;
    if (_seen != _at) return;
    final run = _callback!;
    _callback = null;
    await run();
  }

  @override
  Future<ObjectInfo?> head(String key) async {
    final info = await inner.head(key);
    await _answered('head', key);
    return info;
  }

  @override
  Future<Uint8List> read(String key) async {
    final bytes = await inner.read(key);
    await _answered('read', key);
    return bytes;
  }
}
