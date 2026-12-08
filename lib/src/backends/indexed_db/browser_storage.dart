import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:cellar/src/backends/indexed_db/browser_persistence.dart';

/// The persistence of the origin this window or worker runs in, read from
/// `navigator.storage` of the global scope, so it loads in a worker.
///
/// Each of the two Storage API calls is left out when the property or the
/// method is missing: `persist` is exposed to a window only.
BrowserPersistence browserPersistence() {
  final navigator = globalContext.getProperty<JSAny?>('navigator'.toJS);
  final storage = navigator.isUndefinedOrNull
      ? null
      : (navigator! as JSObject).getProperty<JSAny?>('storage'.toJS);
  if (storage.isUndefinedOrNull) {
    return const BrowserPersistence(persisted: null, persist: null);
  }
  final manager = storage! as JSObject;

  Future<bool> Function()? call(String method) {
    if (!manager.has(method)) return null;
    return () async {
      final answer = manager.callMethod<JSPromise<JSBoolean>>(method.toJS);
      return (await answer.toDart).toDart;
    };
  }

  return BrowserPersistence(
    persisted: call('persisted'),
    persist: call('persist'),
  );
}
