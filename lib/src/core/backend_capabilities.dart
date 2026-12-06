import 'package:cellar/src/core/chunk_store_backing.dart';
import 'package:cellar/src/core/database_file_host.dart';
import 'package:cellar/src/core/object_mover.dart';
import 'package:cellar/src/core/other_writers.dart';
import 'package:cellar/src/core/stored_bytes.dart';

/// What a backend can do beyond the `StorageBackend` contract, as a value.
///
/// Each field is the object to call, or null when the backend cannot do it.
/// A caller never asks what type a backend is: it reads
/// `backend.capabilities.databaseFiles` and gets the host, or null.
///
/// Every field is required in the full constructor. A capability added to
/// cellar later stops every caller of that constructor from compiling until
/// it decides what to offer, which is what keeps a wrapper from hiding one
/// by forgetting it. A wrapper builds its value from its inner backend's
/// and never offers what it cannot deliver.
final class BackendCapabilities {
  /// A backend that offers each capability named here, or null for the ones
  /// it does not.
  const BackendCapabilities({
    required this.databaseFiles,
    required this.chunkStore,
    required this.move,
    required this.storedBytes,
    required this.conditions,
    required this.otherWriters,
  });

  /// A backend that offers nothing beyond the contract.
  ///
  /// A wrapper that does not understand its inner backend's capabilities
  /// uses this: it then never offers what it cannot deliver, and keeps
  /// compiling when cellar adds a capability.
  const BackendCapabilities.none()
    : databaseFiles = null,
      chunkStore = null,
      move = null,
      storedBytes = null,
      conditions = false,
      otherWriters = null;

  /// The host of database files, or null when this backend cannot hold a
  /// file an engine opens in place.
  final DatabaseFileHost? databaseFiles;

  /// The atomic record steps the chunk layer uses over this backend, or null
  /// when the layer must do the same work in ordered single-record steps.
  final ChunkStoreBacking? chunkStore;

  /// The mover that moves an object to another key as one step of its store,
  /// or null when a move must copy the object and delete the source.
  final ObjectMover? move;

  /// What this backend says about the stored bytes of its objects as it
  /// changes them, or null when it says nothing and a caller must walk the
  /// listing to know a total. A wrapper offers its inner backend's reports
  /// only when they still speak of the keys the wrapper's own listing
  /// returns.
  final StoredBytesReporter? storedBytes;

  /// Whether this backend checks `ifAbsent` and `ifMatch` as part of the
  /// change itself, so that no other change of the key lands between the
  /// check and the change, and gives every object an `ObjectInfo.version`.
  /// A backend that answers false throws `ConditionsUnsupportedError` for a
  /// call that carries a condition, before it changes anything, and returns
  /// null versions. A wrapper answers true only when it passes every
  /// condition to a backend that does.
  final bool conditions;

  /// What this backend knows of other instances that change the same store,
  /// or null when it cannot tell: a caller that keeps a total then works as
  /// it does for a store with one writer. A wrapper offers its inner backend's
  /// object, unchanged.
  final OtherWriters? otherWriters;
}
