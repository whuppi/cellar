import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/rules/error_rekeying.dart';

/// Turns the backend key of an error into the key the caller used.
abstract final class ScopeErrors {
  // ══════════════════════════════════════════════════════════════════════════
  // ERRORS NAME THE CALLER'S KEY
  // ══════════════════════════════════════════════════════════════════════════
  //
  // The tenant prefix is how a scope stores keys, and nothing a caller sees.
  // Every call that reaches the backend runs in `_forCaller` or
  // `_forCallerStream` of the scope, which rethrow a [StorageError] that names a key under
  // the prefix as the same error naming the key the caller wrote. A call that
  // involves two scopes says which key belongs to which: [known] maps the
  // backend keys the call used to the caller's, and [prefix] is taken off any
  // other key: the one of the scope that owns it (a conflicting key lives where the
  // destination does). Errors the scope itself raises name the caller's key
  // already and never pass through here.

  /// The key the caller wrote for the backend key [backendKey], or null when
  /// it is not under [prefix].
  static String? _callerKey(
    String backendKey,
    Map<String, String> known,
    String? prefix,
  ) {
    final mapped = known[backendKey];
    if (mapped != null) return mapped;
    if (prefix == null || !backendKey.startsWith('$prefix/')) return null;
    return backendKey.substring(prefix.length + 1);
  }

  /// [error] naming the caller's keys, or [error] itself when none of its keys
  /// is under a prefix. The type, the cause and the stack are kept.
  static StorageError of(
    StorageError error,
    Map<String, String> known,
    String? prefix,
  ) {
    if (error is VolumeInUseError) {
      return VolumeInUseError([
        for (final key in error.keys) _callerKey(key, known, prefix) ?? key,
      ]);
    }
    final key = error.key;
    final named = key == null ? null : _callerKey(key, known, prefix);
    if (error is KeyConflictError) {
      final other = _callerKey(error.conflictsWith, known, prefix);
      if (named == null && other == null) return error;
      return KeyConflictError(
        named ?? key ?? '',
        conflictsWith: other ?? error.conflictsWith,
      );
    }
    return named == null ? error : rekeyed(error, named);
  }

  /// [error] naming the caller's key, or [error] itself when its key is null
  /// or not under a prefix.
  static CapabilityMissingError _callersCapability(
    CapabilityMissingError error,
    Map<String, String> known,
    String? prefix,
  ) {
    final key = error.key;
    final named = key == null ? null : _callerKey(key, known, prefix);
    return named == null ? error : rekeyedCapability(error, named);
  }

  /// Runs [call] with the errors it throws naming the caller's keys.
  static Future<T> map<T>(
    Future<T> Function() call,
    Map<String, String> known,
    String? prefix,
  ) async {
    try {
      return await call();
    } on StorageError catch (error, stack) {
      final named = of(error, known, prefix);
      if (identical(named, error)) Error.throwWithStackTrace(error, stack);
      Error.throwWithStackTrace(named, stack);
    } on CapabilityMissingError catch (error, stack) {
      final named = _callersCapability(error, known, prefix);
      if (identical(named, error)) Error.throwWithStackTrace(error, stack);
      Error.throwWithStackTrace(named, stack);
    }
  }

  /// [source] with the errors it ends in naming the caller's keys.
  static Stream<List<int>> mapStream(
    Stream<List<int>> source,
    Map<String, String> known,
    String? prefix,
  ) async* {
    try {
      await for (final chunk in source) {
        yield chunk;
      }
    } on StorageError catch (error, stack) {
      final named = of(error, known, prefix);
      if (identical(named, error)) Error.throwWithStackTrace(error, stack);
      Error.throwWithStackTrace(named, stack);
    } on CapabilityMissingError catch (error, stack) {
      final named = _callersCapability(error, known, prefix);
      if (identical(named, error)) Error.throwWithStackTrace(error, stack);
      Error.throwWithStackTrace(named, stack);
    }
  }
}
