import 'package:cellar/src/contract/capabilities/age_stamper.dart';
import 'package:cellar/src/contract/capabilities/leftover_sweeper.dart';
import 'package:cellar/src/contract/capabilities/object_materializer.dart';
import 'package:cellar/src/contract/capabilities/object_mover.dart';
import 'package:cellar/src/contract/capabilities/object_verifier.dart';
import 'package:cellar/src/contract/capabilities/other_writers.dart';
import 'package:cellar/src/contract/capabilities/storage_persistence.dart';
import 'package:cellar/src/contract/capabilities/store_clearer.dart';
import 'package:cellar/src/contract/capabilities/stored_bytes.dart';
import 'package:cellar/src/contract/capabilities/volume_host.dart';
import 'package:cellar/src/contract/key_locks.dart';
import 'package:cellar/src/contract/store_access.dart';

/// What a backend can do beyond the `StorageBackend` contract, as a value.
///
/// Each field is the object to call, or null when the backend cannot do it.
/// A caller never asks what type a backend is: it reads
/// `backend.capabilities.volumes` and gets the host, or null.
///
/// Every field is required in the full constructor. A capability added after
/// 2.0.0 is an optional parameter that defaults to not offered. Not offered is
/// always a correct answer. A wrapper builds its value from its inner
/// backend's and never offers what it cannot deliver.
final class BackendCapabilities {
  /// A backend that offers each capability named here, or null for the ones
  /// it does not.
  const BackendCapabilities({
    required this.volumes,
    required this.mover,
    required this.storedBytes,
    required this.conditions,
    required this.encryption,
    required this.otherWriters,
    required this.verifier,
    required this.materializer,
    required this.persistence,
    required this.leftovers,
    required this.ageStamps,
    required this.clearer,
    required this.keyLocks,
    required this.storeAccess,
  });

  /// A backend that offers nothing beyond the contract.
  ///
  /// A wrapper that does not understand its inner backend's capabilities
  /// uses this: it then never offers what it cannot deliver, and keeps
  /// compiling when cellar adds a capability.
  const BackendCapabilities.none()
    : volumes = null,
      mover = null,
      storedBytes = null,
      conditions = false,
      encryption = false,
      otherWriters = null,
      verifier = null,
      materializer = null,
      persistence = null,
      leftovers = null,
      ageStamps = null,
      clearer = null,
      keyLocks = null,
      storeAccess = null;

  /// The host of volumes, or null when this backend cannot hold a space an
  /// engine opens in place.
  final VolumeHost? volumes;

  /// The mover that moves an object to another key as one call of this backend,
  /// or null when the caller must copy the object and delete the source.
  final ObjectMover? mover;

  /// What this backend says about the stored bytes of its objects as it
  /// changes them, or null when it says nothing and a caller must walk the
  /// listing to know a total. A wrapper offers its inner backend's reports
  /// only when they still speak of the keys the wrapper's own listing
  /// returns.
  final StoredBytesReporter? storedBytes;

  /// Whether this backend checks `ifAbsent` and `ifMatch` as part of the
  /// change itself, so that no other change of the key lands between the
  /// check and the change, and gives every object an `ObjectInfo.etag`.
  /// A backend that answers false throws `CapabilityMissingError` for a
  /// call that carries a condition, before it changes anything, and returns
  /// null etags. A wrapper answers true only when it passes every
  /// condition to a backend that does.
  final bool conditions;

  /// Whether this backend stores an object encrypted when a write asks for it
  /// with `WriteOptions.encrypt` true: `EncryptedBackend` does. A backend that
  /// answers false throws `CapabilityMissingError` for such a write, before a
  /// byte is stored. A wrapper that passes the options of a write on answers
  /// what its inner backend answers.
  final bool encryption;

  /// What this backend knows of other instances that change the same store,
  /// or null when it cannot tell: a caller that keeps a total then works as
  /// it does for a store with one writer. A wrapper offers its inner backend's
  /// object unchanged, or null.
  final OtherWriters? otherWriters;

  /// What removes the leftovers of dead work during a long run, or null when
  /// the backend has nothing to prove dead. A wrapper offers its inner
  /// backend's object. One that leaves leftovers of its own, as
  /// `ChunkedBackendUpgrade` does, offers a sweeper that removes both.
  final LeftoverSweeper? leftovers;

  /// What writes the time an object ages from on an object that is already
  /// stored, or null when the backend cannot. An age rule counts an object
  /// without a stamp from `ObjectInfo.lastModified`. A wrapper offers its inner
  /// backend's object only when it changes neither the keys nor the etags of
  /// the objects it describes. The encryption layer offers it.
  final AgeStamper? ageStamps;

  /// What checks one object's stored bytes against the checksum kept with
  /// it, or null when this backend keeps none. A wrapper offers its inner
  /// backend's verifier only when the bytes it stores are the inner ones.
  final ObjectVerifier? verifier;

  /// What hands out a stored object as a platform-local handle (a file path
  /// on native, a Blob URL on web), or null when this backend has no file or
  /// URL to point at. A wrapper offers its inner backend's materializer only
  /// when it can still hand out a handle of the object it stores.
  final ObjectMaterializer? materializer;

  /// What reads, and asks the system to grant, the persistence of the storage
  /// this backend writes to, or null when it cannot tell where its bytes
  /// live: the system's own rules for them are then unknown to a caller. A
  /// wrapper offers its inner backend's object unchanged, since it does not
  /// change where the bytes live, or null.
  final PersistencePermission? persistence;

  /// What removes every object, every volume and what the reserved space of
  /// this store holds (see [StoreClearer] for what stays), or null when this
  /// backend cannot: `Cellar.clearBucket` then removes the objects and the
  /// known volumes, and its doc says so. A wrapper that keeps a record of its
  /// own in the store offers a clearer that clears the inner store and writes
  /// that record again, as the encryption layer does; any other offers its
  /// inner backend's object unchanged, or null.
  final StoreClearer? clearer;

  /// The locks on keys that hold between instances of this store, or null
  /// when this backend cannot offer them. A wrapper offers its inner
  /// backend's object only when its keys are the inner backend's keys. The
  /// `ForwardingBackend` offers null, since a subclass may rename keys.
  final KeyLocks? keyLocks;

  /// Whether this build can use the store now, and each change of that, or
  /// null when the store has no other opener to wait for: a native store is
  /// always free. A wrapper offers its inner backend's reporter, since the
  /// store is the inner one's.
  final StoreAccessReporter? storeAccess;
}
