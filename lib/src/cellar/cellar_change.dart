import 'package:cellar/src/contract/capabilities/stored_bytes.dart';
import 'package:cellar/src/contract/errors.dart';

/// A change a cellar made to its store, announced on `Cellar.changes`.
///
/// An event means the key or prefix may have changed. A call that fails after
/// it began to change the store announces too. The event arrives after the
/// backend call returned, so a listener that re-reads the key sees the new
/// bytes.
///
/// A minor version may add a subtype: a `switch` has a last branch for one it
/// does not name. A
/// listener that asks only whether a key changed uses [touches].
///
/// Keys and prefixes are spelled the way the caller spelled them, before
/// `Cellar.keyPrefix` is applied. [bucket] is the resolved bucket name —
/// the `bucket:` argument, or `Cellar.defaultBucket` when it was omitted.
abstract final class CellarChange {
  /// Announce a change in [bucket], the resolved bucket name.
  const CellarChange(this.bucket);

  /// The resolved bucket the change landed in.
  final String bucket;

  /// Whether this change covers [key] in [bucket], both unprefixed.
  bool touches(String key, {required String bucket});
}

/// One key changed: a write, a metadata update, a delete, a copy target,
/// one object a lifecycle pass evicted.
final class KeyChanged extends CellarChange {
  /// Announce that [key] changed in [bucket].
  const KeyChanged(super.bucket, this.key);

  /// The key the caller passed, without `Cellar.keyPrefix`.
  final String key;

  @override
  bool touches(String key, {required String bucket}) =>
      bucket == this.bucket && key == this.key;
}

/// Every key under a prefix changed: a prefix delete, a bucket clear, a
/// bucket move. The empty prefix means the whole bucket. A lifecycle
/// pass is not one of these — it names each key it evicted.
final class PrefixChanged extends CellarChange {
  /// Announce that everything under [prefix] changed in [bucket].
  const PrefixChanged(super.bucket, this.prefix);

  /// The prefix the caller passed, without `Cellar.keyPrefix`.
  final String prefix;

  @override
  bool touches(String key, {required String bucket}) =>
      bucket == this.bucket && key.startsWith(prefix);
}

/// Runs [change], one call of the facade that changes the store, and hands
/// [events] to [announce]: when the call returns, and when it fails after it
/// may have changed an object. The call makes each of its changes as a step of
/// the [ChangeSteps] it is given, and those say whether it did: an error that
/// comes before the first change announces nothing, and the same error after
/// one announces.
Future<void> announcingChange(
  Future<void> Function(ChangeSteps steps) change,
  List<CellarChange> events,
  void Function(CellarChange change) announce,
) async {
  final steps = ChangeSteps();
  try {
    await change(steps);
  } catch (error, stack) {
    if (steps.mayHaveChanged) events.forEach(announce);
    Error.throwWithStackTrace(error, stack);
  }
  events.forEach(announce);
}

/// The changes one call of the facade makes to objects, each a call of the
/// store, and whether one of them may have changed an object.
///
/// A transfer checks that the destination can encrypt an encrypted object
/// before that object's first step. So the refusal of a call that names one key
/// changed nothing, and a bulk call it ends has changed the objects before it.
final class ChangeSteps {
  /// Whether a step ended well, or failed in a way that does not say that it
  /// changed nothing.
  bool get mayHaveChanged => _mayHaveChanged;
  bool _mayHaveChanged = false;

  /// Runs [call], which makes one commit. A refusal comes before the commit,
  /// so it changed nothing; any other failure can come after it. [unchanged]
  /// names an error of the caller's own that ends the call before the commit.
  Future<T> step<T>(
    Future<T> Function() call, {
    bool Function(Object error)? unchanged,
  }) async {
    try {
      final result = await call();
      _mayHaveChanged = true;
      return result;
    } catch (error, stack) {
      if (!_refusesCommit(error) && !(unchanged?.call(error) ?? false)) {
        _mayHaveChanged = true;
      }
      Error.throwWithStackTrace(error, stack);
    }
  }

  /// Runs [call], which can make several commits inside the store (a prefix
  /// delete, a clear, a move), so a refusal can come after one of them. What
  /// the store reports to [reporter] meanwhile then says whether it changed
  /// anything; with no reporter it may have.
  Future<void> manyCommits(
    Future<void> Function() call,
    StoredBytesReporter? reporter,
  ) async {
    var reported = false;
    final stopListening = reporter?.listen((_) => reported = true);
    try {
      await call();
      _mayHaveChanged = true;
    } catch (error, stack) {
      if (!_refusesCall(error) &&
          (reporter == null || reported || !_refusesCommit(error))) {
        _mayHaveChanged = true;
      }
      Error.throwWithStackTrace(error, stack);
    } finally {
      stopListening?.call();
    }
  }

  /// Whether [error] is found before any commit of a call, however many
  /// commits the call makes.
  static bool _refusesCall(Object error) =>
      error is ArgumentError ||
      error is InvalidKeyError ||
      error is KeyConflictError ||
      error is ObjectNotFoundError ||
      error is EncryptionKeyMissingError;

  /// Whether [error] says that the commit it ended was not made.
  static bool _refusesCommit(Object error) =>
      _refusesCall(error) ||
      error is PreconditionFailedError ||
      error is CapabilityMissingError ||
      error is IncompatibleStoreError ||
      error is StateError;
}
