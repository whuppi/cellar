import 'dart:async';
import 'dart:isolate';

/// Completes on a later turn of the event loop: every microtask queued before
/// it has run, and so has everything those queued. Not a timer.
Future<void> eventLoopTurn() {
  final done = Completer<void>();
  final port = RawReceivePort();
  port.handler = (Object? _) {
    port.close();
    done.complete();
  };
  port.sendPort.send(null);
  return done.future;
}
