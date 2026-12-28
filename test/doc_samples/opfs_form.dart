import 'dart:async';
import 'dart:js_interop';

import 'package:cellar/cellar.dart';
import 'package:web/web.dart' as web;

/// A database in a folder volume, run by the app's own worker over the folder.
/// drift's stable setup, `WasmDatabase.open`, chooses its own place for the
/// database, so this form runs package:sqlite3 directly. One query at a time.
final class OpfsDatabase {
  OpfsDatabase._(this._port);

  final web.MessagePort _port;
  Completer<String>? _pending;

  /// Opens the database of [volume] in the worker. The worker's first answer
  /// is `opened`, or the error that stopped it.
  static Future<OpfsDatabase> open(VolumeOpfsDirectory volume) async {
    final worker = web.Worker('volume_worker.dart.js'.toJS);
    final channel = web.MessageChannel();
    final database = OpfsDatabase._(channel.port1);
    channel.port1.onmessage = (web.MessageEvent event) {
      database._answer(event);
    }.toJS;
    final opened = database._expectAnswer();
    worker.postMessage(volume.path.toJS, [channel.port2].toJS);
    final answer = await opened;
    if (answer != 'opened') {
      throw StateError('the worker could not open ${volume.key}: $answer');
    }
    return database;
  }

  /// Runs [sql] in the worker and answers its rows as JSON: a list of rows,
  /// each a list of text and numbers.
  Future<String> query(String sql) {
    final answer = _expectAnswer();
    _port.postMessage(sql.toJS);
    return answer;
  }

  Future<String> _expectAnswer() {
    final answer = Completer<String>();
    _pending = answer;
    return answer.future;
  }

  void _answer(web.MessageEvent event) {
    final pending = _pending;
    _pending = null;
    pending?.complete((event.data! as JSString).toDart);
  }
}
