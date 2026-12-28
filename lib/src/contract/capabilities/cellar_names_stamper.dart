import 'package:meta/meta.dart';

/// A backend that can rewrite cellar's own metadata names of an object and
/// keep its etag, its times and its age stamp.
@internal
abstract interface class CellarNamesStamper {
  /// Replaces the names that begin `cellar.` in the object's metadata with
  /// those [rewrite] answers. Throws [StateError] when [rewrite] changes any
  /// other name. With [ifMatch], only when the etag is that one.
  ///
  /// A key that holds no object throws `ObjectNotFoundError`, or
  /// `PreconditionFailedError` when [ifMatch] is given.
  Future<void> stampCellarNames(
    String key,
    Map<String, String> Function(Map<String, String> metadata) rewrite, {
    String? ifMatch,
    bool durable = true,
  });
}
