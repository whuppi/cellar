/// A tab of cellar 1.0.0, as a worker: it opens its database at version 1 and
/// keeps the connection, with no `versionchange` handler, so a newer build's
/// open waits for it. Invoked ONLY by the web suite.
library;

import 'dart:async';
import 'dart:js_interop';

import 'package:web/web.dart' as web;

import '../../harness/step_log.dart';

const _script = r'''
let db = null;
self.onmessage = (event) => {
  const cut = event.data.indexOf('\n');
  const op = cut < 0 ? event.data : event.data.slice(0, cut);
  if (op === 'open') {
    const name = event.data.slice(cut + 1);
    const request = indexedDB.open(name, 1);
    request.onupgradeneeded = () => request.result.createObjectStore('files');
    request.onsuccess = () => {
      db = request.result;
      self.postMessage('open');
    };
    request.onerror = () => self.postMessage('error\n' + String(request.error));
  } else if (op === 'close') {
    if (db) db.close();
    db = null;
    self.postMessage('closed');
  }
};
''';

/// One 1.0.0 tab, held in a worker until [close] or [terminate].
final class OldTabStandIn {
  OldTabStandIn._(this._worker, this._url) {
    _worker.onmessage = ((web.MessageEvent event) {
      _replies.add((event.data as JSString).toDart);
    }).toJS;
  }

  final web.Worker _worker;
  final String _url;
  final StreamController<String> _replies =
      StreamController<String>.broadcast();

  /// Opens [databaseName] at version 1 and keeps it open.
  static Future<OldTabStandIn> open(String databaseName) async {
    final blob = web.Blob(
      [_script.toJS].toJS,
      web.BlobPropertyBag(type: 'text/javascript'),
    );
    final url = web.URL.createObjectURL(blob);
    final worker = web.Worker(url.toJS);
    final tab = OldTabStandIn._(worker, url);
    final opened = tab._next();
    worker.postMessage('open\n$databaseName'.toJS);
    final reply = await opened.boundedStep(
      const Duration(seconds: 20),
      'the 1.0.0 tab opens $databaseName',
    );
    if (reply != 'open') {
      tab.terminate();
      throw StateError('the 1.0.0 tab failed to open: $reply');
    }
    return tab;
  }

  Future<String> _next() => _replies.stream.first;

  /// Closes the connection, as a tab that goes away does.
  Future<void> close() async {
    final closed = _next();
    _worker.postMessage('close'.toJS);
    await closed.boundedStep(
      const Duration(seconds: 20),
      'the 1.0.0 tab closes its connection',
    );
  }

  /// Ends the worker with its connection, as a closed tab does.
  void terminate() {
    _worker.terminate();
    web.URL.revokeObjectURL(_url);
    unawaited(_replies.close());
  }
}
