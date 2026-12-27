/// Runs the `no-blob-put` variant: the browser's
/// `IDBObjectStore.put` refuses a Blob value, as a browser that cannot store a
/// Blob does. The patch is installed before the suite loads; the variant runs
/// its own battery only, since under it every full part fails by design.
///
/// Run with `make test-web VARIANT=no-blob-put`.
@TestOn('browser')
library;

import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:test/test.dart';

import '../platform/web/indexed_db_no_blob_put_battery.dart';
import '../platform/web/test_databases.dart';

void main() {
  endDatabasesWithTheirTest();
  _refuseBlobPuts();
  runNoBlobPutBattery();
}

/// Replaces `IDBObjectStore.prototype.put` with a function that throws the
/// browser's `DataCloneError` for a Blob value and otherwise calls the original
/// with the same `this`. Built in JS, so the throw is a real DOMException.
void _refuseBlobPuts() {
  final store = globalContext
      .getProperty<JSObject>('IDBObjectStore'.toJS)
      .getProperty<JSObject>('prototype'.toJS);
  final original = store.getProperty<JSFunction>('put'.toJS);
  final factory = globalContext
      .getProperty<JSFunction>('Function'.toJS)
      .callAsConstructor<JSFunction>(
        'original'.toJS,
        'return function (value, key) {'
                ' if (value instanceof Blob) {'
                ' throw new DOMException("the browser refuses a Blob value", "DataCloneError"); }'
                ' return original.apply(this, arguments); }'
            .toJS,
      );
  store.setProperty('put'.toJS, factory.callAsFunction(null, original));
}
