import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:cellar/src/backends/indexed_db/browser/browser_persistence.dart';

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

  // Each method's name is written at its own call, never passed in a
  // variable: the scan of this folder's browser calls reads a name only where
  // it is a literal.
  Future<bool> answer(JSPromise<JSBoolean> promise) async =>
      (await promise.toDart).toDart;

  return BrowserPersistence(
    persisted: manager.has('persisted')
        ? () async =>
              answer(manager.callMethod<JSPromise<JSBoolean>>('persisted'.toJS))
        : null,
    persist: manager.has('persist')
        ? () async =>
              answer(manager.callMethod<JSPromise<JSBoolean>>('persist'.toJS))
        : null,
  );
}
