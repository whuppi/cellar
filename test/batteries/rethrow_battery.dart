import 'dart:async';

import 'package:test/test.dart';

import '../harness/timeouts.dart';

final class _OriginalError extends Error {}

/// The original throw site: the stack captured here must reach the caller.
Never _throwOriginal(Object error, void Function(StackTrace) onThrow) {
  final trace = StackTrace.current;
  onThrow(trace);
  Error.throwWithStackTrace(error, trace);
}

Future<void> _failAfterAwait(
  Object error,
  void Function(StackTrace) onThrow,
) async {
  await Future<void>.value();
  _throwOriginal(error, onThrow);
}

/// The shape that traps dart2wasm when the catch rethrows
/// (dart-lang/sdk#64892): an error caught after an await, a nested try/catch
/// that catches a throw in the catch block, then the throw of the original
/// error, inside an enclosing try/finally.
Future<void> _caughtThenThrown(
  Object error,
  void Function(StackTrace) onThrow,
  void Function() cleanedUp,
) async {
  try {
    try {
      await _failAfterAwait(error, onThrow);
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
        StackTrace? atThrow;
        Object? caught;
        StackTrace? trace;
        try {
          await _caughtThenThrown(original, (stack) => atThrow = stack, () {
            cleaned = true;
          });
        } catch (error, stack) {
          caught = error;
          trace = stack;
        }
        expect(caught, same(original));
        expect(cleaned, isTrue, reason: 'the finally runs');
        expect(atThrow, isNotNull);
        expect(
          identical(trace, atThrow) || '$trace' == '$atThrow',
          isTrue,
          reason: 'the error arrives with the original throw site\'s stack',
        );
      },
      timeout: t(10),
    );
  });
}
