/// A caller's stream inside work whose failures are typed.
library;

import 'dart:async';

/// An error of the caller's own stream, on its way out of the typed work.
final class _CallerStreamFailure implements Exception {
  _CallerStreamFailure(this.error, this.stack);

  final Object error;
  final StackTrace stack;
}

/// Runs [body], work that reads [source], a stream the caller gave, and types
/// the failures of the store it writes to. The stream is not the store: what it
/// throws reaches the caller as it is, whatever its type, so it crosses [body]
/// inside a carrier that no mapping knows.
///
/// [body] must let through what it did not throw itself, unless it is an error
/// of the store: a mapping that takes every object asks [isOfCaller] first.
Future<T> withCallerStream<T>(
  Stream<List<int>> source,
  Future<T> Function(Stream<List<int>> carried) body,
) async {
  // Bound, not `source.transform`: that one is checked against the stream's
  // own type, and refuses a `Stream<Uint8List>`.
  final carried = StreamTransformer<List<int>, List<int>>.fromHandlers(
    handleError: (error, stack, sink) =>
        sink.addError(_CallerStreamFailure(error, stack), stack),
  ).bind(source);
  try {
    return await body(carried);
  } on _CallerStreamFailure catch (failure) {
    Error.throwWithStackTrace(failure.error, failure.stack);
  }
}

/// Whether [error] is one that [withCallerStream] carries for the caller.
bool isOfCaller(Object error) => error is _CallerStreamFailure;
