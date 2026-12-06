/// What a backend knows about instances other than this one that change the
/// same store (another tab, another process, another isolate), offered as
/// `BackendCapabilities.otherWriters`.
///
/// The laws of an implementation:
///
/// - A commit of another instance is never missed. A false alarm costs the
///   caller a walk of the store and is allowed only where the backend's
///   documentation says so.
/// - A commit of this instance, whether it succeeds or fails and however many
///   are in flight, never moves [mark] and never calls a listener.
/// - A commit that is not an object's (the record the lifecycle runner keeps
///   beside its objects) is not counted.
abstract interface class OtherWriters {
  /// A number that is different from an earlier answer when an instance other
  /// than this one has committed a change since that answer. Compare two
  /// answers with "different", never "higher".
  Future<int> mark();

  /// Completes when every commit another instance had counted before the last
  /// [mark] is visible to a listing, or will never be.
  Future<void> settle();

  /// Calls [onSeen] when one of this instance's own commits finds that another
  /// instance has committed since this instance last looked. The call is
  /// synchronous and made from inside the commit, as a stored-bytes report is.
  /// Answers a function that stops it.
  void Function() listen(void Function() onSeen);
}

/// The listeners of an [OtherWriters], for the backends that offer one: call
/// [seen] from inside a commit that finds the count moved by another
/// instance.
final class OtherWritersListeners {
  final List<void Function()> _listeners = [];

  /// Whether any listener is registered.
  bool get isEmpty => _listeners.isEmpty;

  /// Registers [onSeen]; the function it answers stops it.
  void Function() add(void Function() onSeen) {
    _listeners.add(onSeen);
    return () => _listeners.remove(onSeen);
  }

  /// Calls every listener. A listener that throws does not stop the others.
  void seen() {
    for (final listener in List.of(_listeners)) {
      try {
        listener();
      } catch (_) {
        // A notice is told, never a reason to fail a commit.
      }
    }
  }
}
