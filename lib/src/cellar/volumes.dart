import 'package:cellar/src/cellar/scope_volumes.dart';
import 'package:cellar/src/cellar/storage_scope.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/volume.dart';
import 'package:meta/meta.dart';

/// The volumes of a `Cellar` or of one scope: spaces inside a bucket that an
/// engine keeps open and rewrites in place.
///
/// An object lands whole and is never edited where it sits. A volume is the
/// other kind of thing: a database, an index or a model an engine opens where
/// it is and rewrites as it goes. Cellar gives a volume a place and a
/// lifetime and never reads or writes what the engine keeps in it. A volume
/// key follows the rules of an object's key, and a volume and an object may
/// have the same key: they are two spaces. No operation on one object reaches
/// a volume, and no volume appears in an object listing, a count, a lifecycle
/// pass or the stored-bytes total. Of the calls on many objects,
/// `Cellar.copyPrefix`, `movePrefix`, `moveBucket` and `clearBucket` take the
/// volumes along, as `Lifecycle.clearOnOpen` does, and `deletePrefix` leaves
/// them alone.
///
/// **Close every engine on a volume before you move or delete it**; cellar does
/// not coordinate with an engine that has the volume's files open. A delete or
/// a move either succeeds, or throws [VolumeInUseError] having changed nothing,
/// and it never waits on an engine. Where the system refuses to rename a folder
/// with an open file, cellar refuses with [VolumeInUseError]. Elsewhere it does
/// not promise to see the engine. After a move within one filesystem, the files
/// the engine has open are the volume at its new key, and a file the engine
/// creates by its old path fails. After a move to another filesystem the engine
/// writes into files that are gone when it closes, and a volume copied while
/// the engine wrote may be damaged. After a delete it writes into files that
/// are gone when it closes. A volume created later under the old key is never
/// touched by it, and a folder it makes again at its old path is not a volume.
/// See [move] for a database store.
///
/// On the filesystem the path [create] answers is a folder that cellar made
/// inside the volume. Use the path you are given; do not keep it across a
/// move, and do not make it yourself. Cellar deletes later what an engine makes
/// again at an old path. To restore a volume from your own backup, call [create]
/// and copy into the path it answers.
///
/// For example, on Windows some engines cannot open a path of more than 260
/// characters. Give such an engine a short key: about 140 characters fit under
/// a typical application folder, as a guide and not a promise. Cellar itself
/// opens longer paths.
///
/// What a bucket's settings mean for a volume: its location, its backup flag
/// and the key prefix apply. Its size limit, eviction, durability, encryption,
/// checksums and etags do not: the engine encrypts its own file.
///
/// Every call on a `Cellar`'s volumes takes the bucket to use; on a scope's it
/// is always null, since a scope is one bucket. Backends that host no
/// volumes throw `CapabilityMissingError`.
final class Volumes {
  /// Volumes of the buckets [scopeFor] answers; for the scope of one bucket it
  /// answers that scope for a null bucket and refuses any other.
  @internal
  Volumes(StorageScope Function(String? bucket) scopeFor)
    : _scopeFor = scopeFor;

  final StorageScope Function(String? bucket) _scopeFor;

  /// Creates the volume at [key] when there is none; nothing is done when it
  /// exists. The answer is the volume, a value: nothing to close, nothing to
  /// release. Asking makes the volume, so there is no `exists`.
  ///
  /// [form] is the form a new volume takes, or null for the store's default.
  /// A key that has a volume answers it in the form it was made in, so a caller
  /// that needs one form checks the answer's type. Ask [forms] first to learn
  /// what this store can host. A form the store cannot host throws
  /// [CapabilityMissingError], also for a key that has a volume.
  ///
  /// Throws [ArgumentError] naming the bucket when the bucket is under the
  /// cache root, where the system may delete files one at a time.
  Future<Volume> create(String key, {String? bucket, VolumeForm? form}) =>
      _scopeFor(bucket).volumeCreate(key, form);

  /// The forms this store can host for [bucket], asked of the store itself.
  /// It says what can be hosted, never what an engine can open; a form it
  /// leaves out is refused by [create] with [CapabilityMissingError]. Never
  /// empty where the bucket offers volumes.
  ///
  /// On the filesystem the folder form is the only one. Where the store is IndexedDB
  /// the database form is always there, and the folder form is there where the origin
  /// private file system answers. Ask for the folder when your engine runs in a
  /// worker and opens files there. Ask for the database when the engine keeps
  /// its pages in IndexedDB or must run in a page.
  Future<Set<VolumeForm>> forms({String? bucket}) =>
      _scopeFor(bucket).volumeForms();

  /// The keys that have a volume and begin with [prefix] (a raw string
  /// prefix, empty for every key), sorted.
  Future<List<String>> listKeys(String prefix, {String? bucket}) =>
      _scopeFor(bucket).volumeKeys(prefix);

  /// The bytes the volume at [key] holds now, counted from its stored files
  /// or records; the count is paid here and nowhere else. Null for a key with
  /// none; 0 is the size of a volume that holds nothing yet.
  Future<int?> size(String key, {String? bucket}) =>
      _scopeFor(bucket).volumeSize(key);

  /// Deletes the volume at [key]; a key with none is not an error. Throws
  /// [VolumeInUseError] when the system cannot delete it from under an open
  /// engine, leaving the volume as it was.
  Future<void> delete(String key, {String? bucket}) =>
      _scopeFor(bucket).volumeDelete(key);

  /// Copies the volume at [from] to [to], in [toBucket] when it is given.
  /// Throws `ObjectNotFoundError` when [from] has no volume and
  /// `KeyConflictError` when [to] has one.
  ///
  /// Cellar cannot make a copy of a live engine consistent: close the engine
  /// first, or use the engine's own tool for a consistent copy (SQLite's
  /// backup or `VACUUM INTO`, LMDB's copy, RocksDB's checkpoint). Where the
  /// volume is a folder the copy is checked as a net, not a promise: a file
  /// that changed while it was copied fails the copy with
  /// [VolumeInUseError]. Where it is a database no such net exists. A folder
  /// that holds a link, or a file whose name is no text, is refused with a
  /// `WriteError` that names it, since a copy cannot carry it: an engine that
  /// keeps links in its folder is copied with its own tool.
  Future<void> copy(
    String from,
    String to, {
    String? bucket,
    String? toBucket,
  }) =>
      _scopeFor(bucket)
          .copyVolumeToScope(from, _scopeFor(toBucket ?? bucket), to);

  /// Moves the volume at [from] to [to], in [toBucket] when it is given, with
  /// the errors of [copy]. On the filesystem the destination is a new
  /// incarnation with a new path, and cellar never makes the old path again. An
  /// engine that is still open keeps only the files it has open: the doc of
  /// [Volumes] says what becomes of them. Within one bucket of a
  /// database store, only the key changes and the
  /// volume keeps its database or its folder, so an engine that has it open
  /// goes on; ask `create` again for what the engine opens.
  Future<void> move(
    String from,
    String to, {
    String? bucket,
    String? toBucket,
  }) =>
      _scopeFor(bucket)
          .moveVolumeToScope(from, _scopeFor(toBucket ?? bucket), to);
}
