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
///   are in flight, never changes [commitToken].
/// - A commit of the record the lifecycle runner keeps beside its objects is
///   not counted. A change of a volume is counted on the filesystem and on
///   IndexedDB, although no listing shows it: it is a false alarm.
///
/// No 2.x release adds a member or a parameter here. A new ability is a new
/// capability, or a second interface that extends this one.
abstract interface class OtherWriters {
  /// A token of the commits of other instances: a number that is different from an earlier answer when an instance other
  /// than this one has committed a change since that answer. Compare two
  /// answers with "different", never "higher".
  Future<int> commitToken();

  /// Completes when every commit another instance had counted before the last
  /// [commitToken] is visible to a listing, or will never be.
  Future<void> settle();
}
