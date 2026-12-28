// The app's own worker, compiled with dart2js to `volume_worker.dart.js`. It
// opens the folder volume the page sends by path, in this dedicated worker,
// where a synchronous file handle is allowed.
import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';

import 'package:sqlite3/wasm.dart';
import 'package:web/web.dart' as web;

void main() {
  final scope = globalContext as web.DedicatedWorkerGlobalScope;
  scope.onmessage = (web.MessageEvent event) {
    final path = (event.data! as JSString).toDart;
    final port = event.ports.toDart.first;
    unawaited(_serve(path, port));
  }.toJS;
}

Future<void> _serve(String path, web.MessagePort port) async {
  try {
    final sqlite3 = await WasmSqlite3.loadFromUrl(Uri.parse('sqlite3.wasm'));
    // The folder holds two files only: the database and its journal.
    final files = await SimpleOpfsFileSystem.loadFromStorage(path);
    sqlite3.registerVirtualFileSystem(files, makeDefault: true);
    final database = sqlite3.open('/database');
    port.onmessage = (web.MessageEvent event) {
      final sql = (event.data! as JSString).toDart;
      try {
        final rows = database.select(sql).rows;
        port.postMessage(jsonEncode(rows).toJS);
      } on Object catch (error) {
        port.postMessage('error: $error'.toJS);
      }
    }.toJS;
    port.postMessage('opened'.toJS);
  } on Object catch (error) {
    port.postMessage('error: $error'.toJS);
  }
}
