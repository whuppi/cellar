/// Runs the IDENTICAL batteries as web_runner_test.dart, in a real browser
/// that has no `createWritable` on a file handle: the call is deleted from
/// the page before the suite loads, so the backend takes its Blob path
/// (`_useBlobHandles` in indexed_db_backend_web.dart), the path Safari
/// before 26 takes.
///
/// Run with `make test-web VARIANT=no-writable-files`.
@TestOn('browser')
library;

import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:test/test.dart';

import '../platform/web/test_databases.dart';
import 'web_batteries.dart';

void main() {
  endDatabasesWithTheirTest();
  _deleteCreateWritable();

  test(
    'the page has no createWritable, and the backend takes the Blob path',
    () async {
      final handle = globalContext.getProperty<JSAny?>(
        'FileSystemFileHandle'.toJS,
      );
      expect(handle.isUndefinedOrNull, isFalse);
      final prototype = (handle! as JSObject).getProperty<JSAny?>(
        'prototype'.toJS,
      );
      expect((prototype! as JSObject).has('createWritable'), isFalse);

      final notices = <String>[];
      final backend = IndexedDbBackend(
        databaseName: 'cellar_no_writable_probe',
        onNotice: (notice) => notices.add(notice.message),
      );
      addTearDown(backend.dispose);
      final materialized = await backend.capabilities.materializer!
          .materializeStream(
            Stream.value(Uint8List.fromList([1, 2, 3])),
            key: 'media/clip',
          );
      addTearDown(materialized.dispose);
      expect(notices, hasLength(1));
      expect(notices.single, contains('Blob in memory'));
    },
  );

  runWebBatteries();
}

/// Deletes `createWritable` from the prototype of `FileSystemFileHandle`, when
/// the page has one. A page without the class has nothing to delete.
void _deleteCreateWritable() {
  final handle = globalContext.getProperty<JSAny?>('FileSystemFileHandle'.toJS);
  if (handle.isUndefinedOrNull) return;
  final prototype = (handle! as JSObject).getProperty<JSAny?>('prototype'.toJS);
  if (prototype.isUndefinedOrNull) return;
  (prototype! as JSObject).delete('createWritable'.toJS);
}
