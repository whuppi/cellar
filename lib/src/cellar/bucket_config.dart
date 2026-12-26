import 'package:cellar/src/cellar/lifecycle/lifecycle.dart';
import 'package:cellar/src/contract/durability.dart';
import 'package:cellar/src/encryption/encryption_mode.dart';

/// Configuration for a bucket in `Cellar`.
///
/// A bucket is a named, logically-separated section of storage. Each bucket may
/// have an optional [Lifecycle] policy controlling eviction, an
/// `excludeFromBackup` flag saying whether the system's backup leaves it out,
/// and a [Durability] level controlling what a power cut may take back.
///
/// ```dart
/// BucketConfig()                                              // permanent, backed up
/// BucketConfig(lifecycle: Lifecycle.cache(maxBytes: 100<<20)) // 100MB cache
/// BucketConfig(lifecycle: Lifecycle.scratch())                // clear on open
/// BucketConfig(excludeFromBackup: true)                        // kept out of backup
/// BucketConfig(durability: Durability.strict)                 // survive power cuts
/// BucketConfig(checksum: true, verifyReads: true)             // notice damage
/// ```
final class BucketConfig {
  /// Defaults: no lifecycle rules, kept in the system's backup, relaxed
  /// durability, no checksum.
  const BucketConfig({
    this.lifecycle,
    this.excludeFromBackup = false,
    this.durability = Durability.relaxed,
    this.checksum = false,
    this.verifyReads = false,
    this.encryptionMode = EncryptionMode.required,
  });

  /// Eviction rules. Null means the bucket is permanent (no eviction).
  final Lifecycle? lifecycle;

  /// Whether the system's backup must leave this bucket's contents out.
  ///
  /// Default `false`: the bucket is kept in the system's backup, as user data
  /// is expected to be. Set `true` for buckets that hold regenerable data (a
  /// cache, scratch, downloaded models) so they do not use up the user's backup
  /// quota.
  ///
  /// Where the system cannot leave a bucket out, `onNotice` says so once, since
  /// the system may back the bucket up anyway. A bucket placed under
  /// `StorageRoots.noBackup` is left out by the place itself, where the system
  /// has one; a bucket that was under `StorageRoots.persistent` before that
  /// root was given stays there until the app moves its folder.
  /// `docs/ARCHITECTURE.md` lists what each system does.
  ///
  /// Independent of `Lifecycle.purgeable`: a permanent bucket can be kept out
  /// of the backup, and a cache can be backed up. Different axes.
  ///
  /// A changed setting holds from the first call that uses the bucket after the
  /// next open: `true` then excludes the bucket's folder (or at its first
  /// write, when the folder is not there yet), and `false` takes that exclusion
  /// off. With `false`, cellar takes off only an exclusion that is its own, so
  /// one the app or the user set stays. With `true`, an exclusion that is on
  /// the folder already becomes cellar's own, and a later `false` takes it off.
  /// The bucket's folder is cellar's: the only other party that
  /// could exclude it is the app, and it does that through this flag.
  ///
  /// When the system refuses a change, `onNotice` names it once per failed
  /// attempt and the next open tries again. A failed exclusion leaves the
  /// bucket backed up; a failed removal leaves it excluded. A backup flag
  /// never fails a write.
  final bool excludeFromBackup;

  /// What a power cut may take back from this bucket's writes.
  ///
  /// [Durability.relaxed] (the default) never leaves a corrupt object but
  /// may lose the last writes before a cut. [Durability.strict] also keeps
  /// every write that has returned, at a higher cost per write where the
  /// disk charges one for a full flush.
  ///
  /// Where the store is a database, the level is its write transaction's
  /// durability option: `strict` asks it to wait for the disk before it
  /// reports the commit, `relaxed` lets it answer sooner. The system may
  /// still evict the store's data whatever the level.
  final Durability durability;

  /// Whether every object of the bucket is stored with the CRC-32 of its
  /// stored bytes, so that damage to them can be noticed: by `Cellar.verify`,
  /// and by every whole read when [verifyReads] is set.
  ///
  /// A CRC-32 detects damage: a bad sector, a write the disk tore, a file that
  /// another program rewrote. It does not say who wrote the bytes or whether
  /// two objects are equal, and it is no defence against a person who changes
  /// them: cellar offers no content digest, since the digest of an
  /// encrypted object's plaintext kept beside it would say what the object
  /// is. In an encrypted bucket the checksum is of the stored ciphertext,
  /// which the encryption layer's own MACs check as well on every read.
  ///
  /// **Cost.** Every byte written is walked once for the checksum. It is
  /// one more entry of the small record every object has, at no further
  /// cost.
  ///
  /// A bucket that turns this on later has older objects without a checksum
  /// (`VerifyOutcome.noChecksum` until they are written again); one that
  /// turns it off keeps what is stored. Neither is an error. A bucket built
  /// by `Cellar.withBackends` ignores this: its backends are the caller's.
  final bool checksum;

  /// Whether a whole read is checked against the checksum of the object.
  ///
  /// `Cellar.read` compares the bytes with the checksum before it returns,
  /// and throws `CorruptedObjectError` when they differ. `Cellar.readStream`
  /// compares when the stream ends and then ends with that error in place of
  /// a normal end: the bytes it delivered before are already with the
  /// caller. An object with no checksum is read as without this flag.
  /// `readRange` and `materialize` are not checked: a handle is a link, a
  /// descriptor or a file the caller reads by itself, and nothing passes
  /// through cellar. The one exception is the decrypted copy of an encrypted
  /// object, which `materialize` makes with a whole read. Allowed without
  /// [checksum]: it then checks whatever has a checksum.
  final bool verifyReads;

  /// What this bucket holds in a cellar that was given encryption; a cellar
  /// without it stores every bucket plain.
  ///
  /// By default every object is encrypted, and an unencrypted one found in the
  /// store is refused with `UnencryptedObjectError`: cellar cannot tell an
  /// object written before the bucket was encrypted from one that another party
  /// put there.
  final EncryptionMode encryptionMode;
}

/// Default bucket name used when `Cellar` is constructed without a
/// `buckets:` map. Apps that don't need multi-bucket storage just
/// use this implicitly.
const String defaultBucketName = 'default';

/// Validates a bucket name.
///
/// Names must match `[a-z][a-z0-9_]*`. Reserved prefix: `system_`.
/// Throws [ArgumentError] on invalid input.
void validateBucketName(String name) {
  if (name.isEmpty) {
    throw ArgumentError.value(name, 'bucketName', 'must not be empty');
  }
  if (name.startsWith('system_')) {
    throw ArgumentError.value(
      name,
      'bucketName',
      'bucket names beginning with "system_" are reserved for cellar internals',
    );
  }
  final pattern = RegExp(r'^[a-z][a-z0-9_]*$');
  if (!pattern.hasMatch(name)) {
    throw ArgumentError.value(
      name,
      'bucketName',
      'must match [a-z][a-z0-9_]* (lowercase letters, digits, underscores; '
          'must start with a letter)',
    );
  }
}
