import 'dart:async';

/// Runs a telling callback, one whose answer is not used. A throw is not the
/// cellar's to act on: it goes once to the zone's uncaught-error handler, and
/// the cellar call that ran the callback carries on.
void tell(void Function() call) {
  try {
    call();
  } catch (error, stack) {
    Zone.current.handleUncaughtError(error, stack);
  }
}

/// Runs an asking callback in background work, whose answer decides. A call
/// that fails answers [safe] and is reported to [report]; so is a call that has
/// not completed after [bound], which answers [safe] at once. The bound stops
/// the wait, not the call, which may still run on.
Future<T> ask<T>(
  FutureOr<T> Function() call, {
  required Duration bound,
  required T safe,
  required void Function(Object error, StackTrace stack) report,
}) async {
  try {
    return await Future<T>.sync(call).timeout(bound);
  } catch (error, stack) {
    report(error, stack);
    return safe;
  }
}
