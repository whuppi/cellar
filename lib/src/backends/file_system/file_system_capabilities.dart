/// The objects `FileSystemBackend` offers in its `capabilities`, each over the
/// parts of the store it calls.
library;

import 'package:cellar/src/backends/file_system/store/commit_clock.dart';
import 'package:cellar/src/backends/file_system/store/handles.dart';
import 'package:cellar/src/backends/file_system/store/leftover_sweep.dart';
import 'package:cellar/src/backends/file_system/store/object_metadata.dart';
import 'package:cellar/src/backends/file_system/store/object_reads.dart';
import 'package:cellar/src/backends/file_system/store/object_transfers.dart';
import 'package:cellar/src/backends/file_system/store/store_clear.dart';
import 'package:cellar/src/backends/file_system/store/store_context.dart';
import 'package:cellar/src/backends/file_system/store/store_opening.dart';
import 'package:cellar/src/contract/capabilities/age_stamper.dart';
import 'package:cellar/src/contract/capabilities/cellar_names_stamper.dart';
import 'package:cellar/src/contract/capabilities/leftover_sweeper.dart';
import 'package:cellar/src/contract/capabilities/object_materializer.dart';
import 'package:cellar/src/contract/capabilities/object_mover.dart';
import 'package:cellar/src/contract/capabilities/object_verifier.dart';
import 'package:cellar/src/contract/capabilities/other_writers.dart';
import 'package:cellar/src/contract/capabilities/store_clearer.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/materialized_object.dart';

/// The mover a `FileSystemBackend` offers as `capabilities.mover`.
final class FileSystemMover implements MetadataRewritingMover {
  /// Made by the backend, over the parts of the store it calls.
  FileSystemMover({required this._transfers});

  final ObjectTransfers _transfers;

  /// Renames the object at [sourceKey] to [destKey], which is another key.
  /// The object keeps its own modification time, unless that would tie the
  /// object it replaces at [destKey] by size and time: then the time moves one
  /// step later, and a filesystem that keeps no distinct time fails the move.
  /// The body is not read, written or flushed: it goes through the commit
  /// step of a write, which commits the destination's sidecar first, renames
  /// the body over the destination, flushes both folders and then deletes the
  /// source's sidecar. A crash leaves the source whole, the destination
  /// whole, or both names for the one body; `head` then answers the object's
  /// own content type and metadata under each. The queue and the lock files of
  /// both keys are held from the stat of the source to the end of the commit,
  /// so a write of either key, by this instance or another, lands before the
  /// move or after it.
  @override
  Future<void> move(String sourceKey, String destKey) =>
      moveRewritingMetadata(sourceKey, destKey, (metadata) => metadata);

  /// [move], where the destination's sidecar holds what [rewrite] answers for
  /// the source's metadata. It is asked once, under the locks of both keys and
  /// before anything on the disk changes. A crash leaves the source with its
  /// own metadata, the destination with the rewritten one, or both names for
  /// the one body, each with its own.
  @override
  Future<void> moveRewritingMetadata(
    String sourceKey,
    String destKey,
    Map<String, String> Function(Map<String, String> sourceMetadata) rewrite,
  ) => _transfers.moveRewritingMetadata(sourceKey, destKey, rewrite);
}

/// What a `FileSystemBackend` offers as `capabilities.otherWriters`.
final class FileSystemOtherWriters implements OtherWriters {
  /// Made by the backend, over the parts of the store it calls.
  FileSystemOtherWriters({required this._clock});

  final CommitClock _clock;

  /// The commits of every other instance on this bucket's folder, as a
  /// number that is different when one has committed (see
  /// [OtherWriters.commitToken]). Reads the clock's file under its lock, in the
  /// order of this instance's own commits of the clock. A folder that does not
  /// exist answers 0 and is not created.
  @override
  Future<int> commitToken() => _clock.commitToken();

  /// Passes through every stripe's lock, so that each commit that was counted
  /// before the last [commitToken] has ended: a commit holds its stripe from
  /// before it counts until its change is visible. A folder that does not exist
  /// has no commit to wait for and is not created.
  @override
  Future<void> settle() => _clock.settle();
}

/// The verifier a `FileSystemBackend` offers as `capabilities.verifier`.
final class FileSystemVerifier implements ObjectVerifier {
  /// Made by the backend, over the parts of the store it calls.
  FileSystemVerifier({required this._reads});

  final ObjectReads _reads;

  @override
  Future<VerifyOutcome> verify(String key) => _reads.verify(key);
}

/// The materializer a `FileSystemBackend` offers as `capabilities.materializer`.
final class FileSystemMaterializer implements StoreFolderMaterializer {
  /// Made by the backend, over the parts of the store it calls.
  FileSystemMaterializer({required this._handles});

  final Handles _handles;

  /// A handle of the stored bytes as they are: [decrypt] changes nothing here,
  /// since only an `EncryptedBackend` over this backend knows of encryption, and
  /// its own materializer decrypts.
  @override
  Future<MaterializedFile> materialize(
    String key, {
    bool decrypt = true,
    bool privateCopy = false,
  }) => _handles.materialize(key, decrypt: decrypt, privateCopy: privateCopy);

  /// Makes a handle of [stream] in a new folder of the handles folder, named as
  /// [materialize] names one. A stream that fails leaves no file.
  @override
  Future<MaterializedFile> materializeStream(
    Stream<List<int>> stream, {
    required String key,
  }) => _handles.materializeStream(stream, key: key);
}

/// The sweeper a `FileSystemBackend` offers as `capabilities.leftovers`.
final class FileSystemSweeper implements LeftoverSweeper {
  /// Made by the backend, over the parts of the store it calls.
  FileSystemSweeper({
    required this._context,
    required this._leftovers,
    required this._opening,
  });

  final StoreContext _context;
  final LeftoverSweep _leftovers;
  final StoreOpening _opening;

  /// Sweep up tombstone files (Windows delete-while-open leftovers), and what a
  /// crash left behind: write temps, and metadata files whose object is gone. A
  /// metadata file whose object is there is never removed, and neither is a
  /// file that is not recognisably cellar's own: a name that only resembles a
  /// temp's, or a metadata file whose content is not a sidecar as cellar writes
  /// one. A metadata file goes only under the lock of its key. A write temp
  /// goes only when a lock proves that its writer is gone, or, with a
  /// [deletionNow], when its owner's file is missing and it has not changed for
  /// 24 hours before that time. On a store with no locks neither goes during a
  /// run.
  ///
  /// It also empties the folders where a delete of a volume and a copy of one
  /// work, which hold only what a crash left, and the handle folders: the trash
  /// at once, and a staging folder or a handle folder by the rule of the write
  /// temps. A folder named as a volume that holds no marker goes at the opening,
  /// under the volume lock, and never here, except on a store with no locks,
  /// where it goes here once nothing in it changed for 24 hours before
  /// [deletionNow].
  ///
  /// A failure is a [WriteError] with an empty key: no object is the cause.
  @override
  Future<void> sweep({DateTime? deletionNow}) async {
    _context.checkNotDisposed();
    await _opening.writing(
      '',
      () => _leftovers.sweep(atOpen: false, deletionNow: deletionNow),
    );
  }
}

/// The stamper a `FileSystemBackend` offers as `capabilities.ageStamps`.
final class FileSystemStamper implements AgeStamper, CellarNamesStamper {
  /// Made by the backend, over the parts of the store it calls.
  FileSystemStamper({required this._metadata});

  final ObjectMetadata _metadata;

  /// Writes [agedFrom] into the sidecar of the object at [key] without
  /// changing its rev or etag, its body or `lastModified`, and reports
  /// nothing. Conditional on [ifMatch]: a missing object or another etag is a
  /// [PreconditionFailedError] and changes nothing.
  ///
  /// For an object with no rev, or one whose body was changed from outside, the
  /// sidecar keeps its own modification time (the epoch when the object had no
  /// sidecar), so the object keeps the weak etag it had before the stamp.
  @override
  Future<void> stamp(
    String key, {
    required DateTime agedFrom,
    required String ifMatch,
  }) => _metadata.stamp(key, agedFrom: agedFrom, ifMatch: ifMatch);

  /// Writes the names that begin `cellar.` into the sidecar as [stamp] writes
  /// the age: the etag, `lastModified`, the body and the age stamp stay, and
  /// nothing is reported. With [durable] a power cut after the call returned
  /// does not bring the old names back, whatever the bucket's durability. On a
  /// volume that has no full flush a stamp promises what a write of the same
  /// bucket does: a `relaxed` one keeps its own level and is told nothing, and a
  /// `strict` one fails with [WriteError].
  ///
  /// A damaged sidecar throws [CorruptedObjectError], whatever [ifMatch] is:
  /// nothing is written, and [rewrite] is not asked.
  @override
  Future<void> stampCellarNames(
    String key,
    Map<String, String> Function(Map<String, String> metadata) rewrite, {
    String? ifMatch,
    bool durable = true,
  }) => _metadata.stampCellarNames(
    key,
    rewrite,
    ifMatch: ifMatch,
    durable: durable,
  );
}

/// The clearer a `FileSystemBackend` offers as `capabilities.clearer`.
final class FileSystemClearer implements StoreClearer {
  /// Made by the backend, over the parts of the store it calls.
  FileSystemClearer({required this._clearing});

  final StoreClear _clearing;

  /// Removes every object and the reserved space, strangers and the files of
  /// live handles included, except the lock files and the owners folder that
  /// live instances hold; the commit counter is kept and counts this clear, and
  /// the format mark stays as it is. A file in the bucket's folder whose name
  /// is no key's stays too. A volume that cannot be removed stays and is named
  /// in one [VolumeInUseError] after everything else is gone. A store whose
  /// format mark is newer than this build is refused with
  /// [IncompatibleStoreError] before anything changes: this build does not know
  /// what a newer major keeps in the reserved folder, so it would leave those
  /// files beside its own mark.
  @override
  Future<void> clear() => _clearing.clear();
}
