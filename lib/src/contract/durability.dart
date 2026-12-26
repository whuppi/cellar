/// How much of a write a power cut may take back, set per bucket with
/// `BucketConfig.durability`.
///
/// Both levels keep every object whole: after a power cut a key holds the
/// object it held before a write, or the new object, never a short, empty
/// or mixed one. The levels differ in one promise only: whether a write
/// that has returned is still there afterwards. A volume without a journal or
/// a write barrier (FAT, exFAT, a network share) holds neither level's promise.
///
/// Where the store is a database, the level is the `durability` option of
/// every write transaction. The store may treat it as a hint, and may evict
/// the origin's data whatever the level.
///
/// A minor version may add a value; switch with a default.
enum Durability {
  /// Survives a process kill, an operating-system crash and a power cut
  /// without corrupting what it leaves. The default.
  ///
  /// The last writes before a power cut may be gone, each one whole: a
  /// write that returned a moment before the cut can leave the old object,
  /// or no object, and a delete that returned can leave the object back.
  ///
  /// It needs each step of a change to reach the disk after the one before it,
  /// not to be there when the call returns.
  ///
  /// For example, on Apple systems this level orders each step after the one
  /// before it on the same disk and does not put it on the media. On Linux and
  /// Android each step is on the disk before the next, and so it is on Windows on
  /// a volume that takes written-through changes (NTFS, ReFS).
  relaxed,

  /// Also survives a power cut after the call returned: a write that has
  /// returned is stored, and a delete that has returned stays deleted.
  ///
  /// On some filesystems this asks the disk to flush to the media, which is
  /// several times slower per write than [relaxed]; on others the two levels
  /// do the same work.
  strict,
}
