import 'package:cellar/src/contract/object_info.dart';

/// The heads read before `canEvict` was asked in one pass, by key. A delete
/// takes its head from here when there is one, so it is made on the etag the
/// question was asked about, and a head is taken once.
final class HeadsSeen {
  final Map<String, ObjectInfo?> _heads = {};

  /// The head read for [key], or null when none was read; a read that found
  /// the object gone is a null head.
  ObjectInfo? remove(String key) => _heads.remove(key);

  /// Keeps [head] as the head read for [key], or a null head for a read that
  /// found the object gone.
  void operator []=(String key, ObjectInfo? head) => _heads[key] = head;
}
