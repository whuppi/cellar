import 'package:cellar/src/contract/object_info.dart';
import 'package:meta/meta.dart';

/// A mover that writes some objects again, and then cannot keep the store date
/// an object with no age stamp ages from. Only the scope knows whether that
/// date counts, and only the mover knows whether it writes the object again, so
/// the scope hands its rule over and no move reads a head to find out.
@internal
abstract interface class AgeKeepingMover implements ObjectMover {
  /// Whether a move of an encrypted object keeps the time it was written. It
  /// does where the store below offers a [MetadataRewritingMover] and the place
  /// it goes to has the same wrapping key; in any other move the object is
  /// written again and may take the time of the move.
  bool get keepsTimeOfSealed;

  /// [move], where an object that is written again gets the age stamp that
  /// [ageToKeep] answers for the source, in the commit that writes it.
  Future<void> moveKeepingAge(
    String sourceKey,
    String destKey,
    DateTime? Function(ObjectInfo source) ageToKeep,
  );
}

/// A mover that can give the destination other metadata than the source's.
@internal
abstract interface class MetadataRewritingMover implements ObjectMover {
  /// [move], where the destination's record holds what [rewrite] answers
  /// for the source's metadata.
  ///
  /// [rewrite] is synchronous and pure. The mover calls it with the source's
  /// metadata as it read it under the guard it holds until its commit, before
  /// it writes the destination. It may call it more than once. What [rewrite]
  /// throws leaves both keys as a caller sees them, and the move throws it.
  /// [rewrite] is called before the store's first change to either key.
  Future<void> moveRewritingMetadata(
    String sourceKey,
    String destKey,
    Map<String, String> Function(Map<String, String> sourceMetadata) rewrite,
  );
}

/// A backend that moves an object to another key as one call, and keeps the
/// time the object was written.
///
/// The filesystem renames the object's file, and the part store writes a new
/// record over the same parts, so neither copies the bytes. IndexedDB copies
/// the parts and commits the move in one step. The encryption layer moves
/// an encrypted object through its inner backend's mover, with its data key
/// sealed for the new place, and keeps the time; over a mover of an
/// application's own it copies the stored bytes and deletes the source, and the
/// destination takes a new time. It does that too when the new place has another
/// wrapping key, and seals the content under a new data key. A backend that
/// offers no mover is moved by `StorageScope.move`, which copies and deletes for
/// it.
///
/// Deliberately NOT part of `StorageBackend`: a backend offers its mover as
/// `BackendCapabilities.mover`; a caller never asks what type a backend is,
/// it reads `backend.capabilities.mover`, which is the mover to call or null.
/// A decorator offers its inner backend's mover only when moving through the
/// decorator gives the same result as moving through the inner backend.
///
/// No 2.x release adds a member or a parameter here. A new ability is a new
/// capability, or a second interface that extends this one.
abstract interface class ObjectMover {
  /// Moves the object at [sourceKey] to [destKey]. A move onto the same key
  /// leaves the object as it is, its etag, age stamp and last-modified time
  /// included, and returns.
  ///
  /// Afterwards [destKey] holds the object with its bytes, content type,
  /// metadata and last-modified time, and [sourceKey] holds none: the time the
  /// object was written stays, as it does when only its metadata changes. Two
  /// moves change that time. The filesystem sets it up to two seconds later
  /// when the object it replaces has the same size and time, and a move that
  /// encrypts the object again gives it a new one. A crash leaves the source
  /// whole, or the destination whole, or both; never neither, and never a
  /// destination that holds one object's bytes with another object's content
  /// type or metadata. A destination that holds an object is replaced.
  ///
  /// Throws `ObjectNotFoundError` naming [sourceKey] when there is no such
  /// object, also when [destKey] is the same key, and changes nothing. The key rule of a write applies to
  /// [destKey]: a move that would make it both an object and a folder of
  /// objects throws `KeyConflictError`, and leaves the source as it was.
  Future<void> move(String sourceKey, String destKey);
}
