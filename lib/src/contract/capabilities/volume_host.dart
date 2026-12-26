import 'package:cellar/src/contract/volume.dart';

/// A backend that can hold volumes.
///
/// Deliberately NOT part of [StorageBackend]: that contract is what every
/// backend can honor, and a remote object store cannot host a space an engine
/// holds open. Backends that can (the filesystem, IndexedDB) implement this
/// beside the contract and offer a host as `BackendCapabilities.volumes`. The
/// host is an object of its own, since a backend's `delete` is an object's. A
/// caller never asks what type a backend is:
/// it reads `backend.capabilities.volumes`, which is the host to call or null.
/// A decorator offers its inner backend's host as it is, or none, as
/// `ForwardingBackend` does, and a backend that is not a host offers none.
///
/// Volumes are outside encryption: the engine owns what it keeps, and an
/// encrypting decorator offers the inner host untouched.
///
/// **The contract:** a delete or a move of a volume either succeeds, or throws
/// `VolumeInUseError` having changed nothing. It never waits on an engine.
///
/// Close every engine on a volume before you move or delete it; cellar does not
/// coordinate with an engine that has the volume's files open. On Windows
/// cellar refuses with `VolumeInUseError` while a file of the volume is open.
/// On other systems it does not promise to see the engine. After a move within
/// one filesystem, the files the engine has open are the volume at its new key,
/// and a file the engine creates by its old path fails. After a move to another
/// filesystem the engine writes into files that are gone when it closes, and a
/// volume copied while the engine wrote may be damaged. After a delete it
/// writes into files that are gone when it closes. A volume created later under
/// the old key is never touched by it, and a folder it makes again at its old
/// path is not a volume. A move within one IndexedDB bucket changes only the
/// volume's key, so the engine stays on the volume.
///
/// On the filesystem the path [create] answers is a folder `data` that cellar
/// made inside the volume. Use the path you are given; do not keep it across a
/// move, and do not make it yourself. A folder that an engine makes again at an
/// old path is not a volume, and cellar deletes it later. On Windows an engine
/// that cannot open a path of more than 260 characters needs a short key: under
/// a typical application folder about 140 characters of key fit, a guide and
/// not a promise. Cellar's own calls have no such limit.
///
/// On IndexedDB an engine that opens a volume again after it was deleted, or
/// moved to another bucket, can make its database or folder again, empty.
/// Cellar never takes it for a volume, and does not delete it.
///
/// No 2.x release adds a member or a parameter here. A new ability is a new
/// capability, or a second interface that extends this one.
///
/// [StorageBackend]: package:cellar/src/contract/storage_backend.dart
abstract interface class VolumeHost {
  /// Creates the volume at [key] when there is none; nothing is done when it
  /// exists. Never touches what an engine keeps in it; asking twice answers
  /// the same volume, also when two instances ask at once. [form] is the form
  /// a new volume takes; null asks for the host's default. A key that has a
  /// volume keeps its form. Throws `CapabilityMissingError` when this host
  /// cannot host [form].
  Future<Volume> create(String key, {VolumeForm? form});

  /// The forms this host can host now, asked of the store itself. It says
  /// what this host can make, never what an engine can open. Never empty
  /// where the host offers volumes.
  Future<Set<VolumeForm>> forms();

  /// The keys that have a volume and begin with [prefix] (a raw string
  /// prefix), sorted.
  Future<List<String>> keys(String prefix);

  /// The bytes the volume at [key] holds now; null for a key with none.
  Future<int?> size(String key);

  /// Deletes the volume at [key]; a key with none is not an error. Throws
  /// `VolumeInUseError` when the substrate cannot remove it from under an open
  /// engine, having changed nothing.
  Future<void> delete(String key);

  /// Copies the volume at [key] to [destKey] on [dest], a host of the same
  /// substrate. Throws `ObjectNotFoundError` when [key] has no volume and
  /// `KeyConflictError` when [destKey] has one. A [dest] of another substrate
  /// is an [ArgumentError]. A volume that is a folder throws
  /// `VolumeInUseError` when a file in it changed during the copy, and
  /// `CapabilityMissingError` where the page cannot write the copy's files. One
  /// that holds a symbolic link, a junction or a file whose name is no text
  /// throws a `WriteError` that names it, since a copy cannot carry it.
  ///
  /// Cellar cannot make a copy of a live engine consistent: close the engine,
  /// or use its own tool for a consistent copy.
  Future<void> copyTo(String key, VolumeHost dest, String destKey);

  /// Moves the volume at [key] to [destKey] on [dest], with the errors of
  /// [copyTo] and the `VolumeInUseError` of [delete]. A move that is one rename
  /// carries links as they are; one to another filesystem is a copy, and refuses
  /// them. On the filesystem the
  /// destination is a new incarnation; on IndexedDB, within one bucket, the
  /// volume keeps its database or its folder and only its key changes.
  Future<void> moveTo(String key, VolumeHost dest, String destKey);
}
