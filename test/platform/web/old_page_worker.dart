/// A tab of cellar 1.0.0 that runs the release's own page, built by
/// tool/compat/web/build_old_page.sh, in a worker of this origin. Each request
/// carries an id, so requests may overlap, and each one is bounded.
/// Invoked ONLY by the cross-version web suite.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';

import 'package:web/web.dart' as web;

import '../../harness/step_log.dart';

/// The page reads `web.window`, which a worker does not have, so the worker's
/// first line makes its own global scope the window.
const String _windowShim = 'self.window = self;\n';

/// One 1.0.0 tab, until [terminate].
final class OldPageWorker {
  OldPageWorker._(this._worker, this._url) {
    _worker.onmessage = ((web.MessageEvent event) {
      _answer((event.data as JSString).toDart);
    }).toJS;
  }

  final web.Worker _worker;
  final String _url;
  final Map<int, Completer<String>> _pending = {};
  int _nextId = 0;

  /// Starts a worker that runs [pageJs], the text of the built page.
  static OldPageWorker start(String pageJs) {
    final blob = web.Blob(
      [(_windowShim + pageJs).toJS].toJS,
      web.BlobPropertyBag(type: 'text/javascript'),
    );
    final url = web.URL.createObjectURL(blob);
    return OldPageWorker._(web.Worker(url.toJS), url);
  }

  /// Opens a Cellar named [name] at version 1, with [keyPrefix], and keeps it
  /// open.
  Future<void> open(String name, {String? keyPrefix}) async =>
      _call('open', keyPrefix == null ? name : '$name\n$keyPrefix');

  /// Writes [text] under [key] as UTF-8, with the content type and metadata.
  Future<void> write(
    String key,
    String text, {
    String? contentType,
    Map<String, String> metadata = const {},
  }) async => _call(
    'write',
    jsonEncode({
      'key': key,
      'text': text,
      'contentType': contentType,
      'metadata': metadata,
    }),
  );

  /// The text stored under [key].
  Future<String> read(String key) => _call('read', key);

  /// Every object the page's Cellar lists, as the page reports it.
  Future<List<Map<String, Object?>>> list() async {
    final decoded = jsonDecode(await _call('list', '')) as List<dynamic>;
    return [
      for (final item in decoded)
        (item as Map<dynamic, dynamic>).cast<String, Object?>(),
    ];
  }

  /// Writes a 9 MiB object under [key]. The reply comes when the write ends.
  Future<void> startBigWrite(String key) async => _call('startBigWrite', key);

  /// Disposes the page's Cellar, as a tab that closes does.
  Future<void> close() async => _call('close', '');

  /// Ends the worker with its connection, as a closed tab does.
  void terminate() {
    _worker.terminate();
    web.URL.revokeObjectURL(_url);
    _pending.clear();
  }

  Future<String> _call(String op, String arguments) {
    final id = _nextId++;
    final completer = Completer<String>();
    _pending[id] = completer;
    _worker.postMessage('$id\n$op\n$arguments'.toJS);
    return completer.future.boundedStep(
      const Duration(seconds: 20),
      'the 1.0.0 page answers $op',
    );
  }

  /// Completes the request a reply names: `<id>\nok\n<result>` or
  /// `<id>\nerror\n<message>`.
  void _answer(String message) {
    final idEnd = message.indexOf('\n');
    final statusEnd = message.indexOf('\n', idEnd + 1);
    final id = int.parse(message.substring(0, idEnd));
    final status = message.substring(idEnd + 1, statusEnd);
    final result = message.substring(statusEnd + 1);
    final completer = _pending.remove(id)!;
    if (status == 'ok') {
      completer.complete(result);
    } else {
      completer.completeError(StateError('the 1.0.0 page: $result'));
    }
  }
}
