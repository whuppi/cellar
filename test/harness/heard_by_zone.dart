import 'dart:async';

/// Runs [work] in a zone of its own and answers the errors that zone's
/// uncaught-error handler got. A failure of [work] itself is thrown to the
/// caller: awaited across the zone it would never arrive, and a test would end
/// by its timeout with no cause.
Future<List<Object>> heardByZone(Future<void> Function() work) async {
  final heard = <Object>[];
  final ended = Completer<(Object, StackTrace)?>();
  unawaited(
    runZonedGuarded(() async {
      try {
        await work();
        ended.complete(null);
      } catch (error, stack) {
        ended.complete((error, stack));
      }
    }, (error, stack) => heard.add(error)),
  );
  if (await ended.future case (final error, final stack)) {
    Error.throwWithStackTrace(error, stack);
  }
  return heard;
}
