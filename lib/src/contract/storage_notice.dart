/// Something the application should know and no operation fails for, as
/// `onNotice` hears it.
///
/// A later minor version may add a field. The constructor is public so an
/// application can test its own callback, and so a backend of your own can tell
/// what it finds.
final class StorageNotice {
  /// A notice that says [message], about [bucket] where it is about one.
  const StorageNotice(this.message, {this.bucket});

  /// What happened, in English, for a log or a developer. The words may change
  /// in any release: never compare them.
  final String message;

  /// The bucket the notice is about. Null for a notice about the whole cellar,
  /// and for one from a backend you built yourself, which does not know the
  /// name of its bucket.
  final String? bucket;

  @override
  String toString() => message;
}
