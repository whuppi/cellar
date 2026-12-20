import 'dart:async';

import 'package:test/test.dart';

import '../harness/timeouts.dart';

final class _OriginalError extends Error {}

/// The original throw site: its name must appear in the stack trace that
/// reaches the caller.
Never _throwOriginal(Object error) {
  throw error;
}

Future<void> _failAfterAwait(Object error) async {
  await Future<void>.value();
  _throwOriginal(error);
}

/// The shape that traps dart2wasm when the catch rethrows
/// (dart-lang/sdk#64892): an error caught after an await, a nested try/catch
/// that catches a throw in the catch block, then the throw of the original
/// error, inside an enclosing try/finally.
Future<void> _caughtThenThrown(Object error, void Function() cleanedUp) async {
  try {
    try {
      await _failAfterAwait(error);
    } catch (error, stack) {
      try {
        throw StateError('inner');
      } catch (_) {}
      Error.throwWithStackTrace(error, stack);
    }
  } finally {
    cleanedUp();
  }
}

void runRethrowBattery() {
  group('Error.throwWithStackTrace', () {
    test(
      'a throw after a caught nested error completes with the original error '
      'and its throw site',
      () async {
        final original = _OriginalError();
        var cleaned = false;
        Object? caught;
        StackTrace? trace;
        try {
          await _caughtThenThrown(original, () {
            cleaned = true;
          });
        } catch (error, stack) {
          caught = error;
          trace = stack;
        }
        expect(caught, same(original));
        expect(cleaned, isTrue, reason: 'the finally runs');
        expect(
          '$trace',
          contains('_throwOriginal'),
          reason: 'the stack trace names the original throw site',
        );
      },
      timeout: t(10),
    );
  });
}
