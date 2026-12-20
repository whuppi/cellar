import 'dart:async';
import 'dart:collection';
import 'dart:js_interop';

import 'package:web/web.dart' as web;

final Queue<Completer<void>> _waiting = Queue();

final web.MessageChannel _channel = web.MessageChannel()
  ..port1.onmessage = ((
    web.MessageEvent _,
  ) => _waiting.removeFirst().complete()).toJS;

/// Completes on a later turn of the event loop: every microtask queued before
/// it has run, and so has everything those queued. Not a timer.
Future<void> eventLoopTurn() {
  final done = Completer<void>();
  _waiting.add(done);
  _channel.port2.postMessage(null);
  return done.future;
}
