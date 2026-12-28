import 'dart:async';
import 'dart:io' show FileSystemException;
import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/format/sidecar.dart';
import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/store/commit_gate.dart';
import 'package:cellar/src/backends/file_system/store/owners.dart';
import 'package:cellar/src/backends/file_system/store/store_context.dart';
import 'package:cellar/src/backends/file_system/store/store_paths.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/object_info.dart';
import 'package:cellar/src/contract/storage_notice.dart';
import 'package:cellar/src/format/record_check.dart' show Carried;
import 'package:cellar/src/foundation/callbacks.dart';
import 'package:cellar/src/foundation/crc32.dart';

/// One object on the disk: its body file and its sidecar, read as a pair that
/// belongs together, and the sidecar written.
final class ObjectPairs {
  /// Made once by the backend, after the parts it works with.
  ObjectPairs({
    required this._context,
    required this._owners,
    required this._paths,
  });
  final StoreContext _context;
  final Owners _owners;
  final StorePaths _paths;

  /// The bytes of [path], or null when it is gone.
  Future<Uint8List?> readFileIfPresent(String path) async {
    try {
      return await _context.os.readFile(path);
    } on FileSystemException catch (error, stack) {
      // The read itself saw that the file is absent. Another look could find
      // one that was put there since, and call this a failed read.
      if (_context.os.isAbsent(error)) return null;
      if (await _context.os.fileExists(path)) {
        Error.throwWithStackTrace(error, stack);
      }
      return null;
    }
  }

  /// Copies [source] onto [temp]; a source that is gone by then is the
  /// missing key [sourceKey], decided by existence as a read is.
  Future<void> copyBody(
    String source,
    String sourceKey,
    String temp,
    Future<void> Function(String from, String to) copy,
  ) async {
    try {
      await copy(source, temp);
    } on FileSystemException catch (error, stack) {
      if (!await _context.os.fileExists(source)) {
        throw ObjectNotFoundError(sourceKey);
      }
      Error.throwWithStackTrace(error, stack);
    }
  }

  /// The etag of the object at [path], or null when there is none: the
  /// modification times of its body and of its metadata file. Inside the
  /// stripe lock of the key it is exact. Outside it, a commit in flight may
  /// show the body of one commit with the metadata file of the next, which no
  /// commit leaves: a check that reads it fails, and the check under the lock
  /// decides.
  Future<String?> _etagAt(String path) async {
    final body = await _context.os.statFile(path);
    if (body == null) return null;
    final (:entry, :sidecarModified, carried: _, damaged: _, raw: _) =
        await readEntry(path, body);
    return etagOf(body, entry, sidecarModified);
  }

  /// The etag of the body [body] read with the [entry] its sidecar gave it.
  String etagOf(FileFacts body, SidecarEntry entry, int? sidecarModified) =>
      fileSystemEtag(
        bodyModified: body.modified.microsecondsSinceEpoch,
        sidecarModified: sidecarModified,
        size: body.size,
        entry: entry,
      );

  /// Throws [PreconditionFailedError] unless the object at [path] meets the
  /// condition: no object for [ifAbsent], the etag [ifMatch] for that. A
  /// call with neither does nothing and touches no file. It changes nothing.
  Future<void> checkCondition(
    String path, {
    required bool ifAbsent,
    required String? ifMatch,
  }) async {
    if (!ifAbsent && ifMatch == null) return;
    if (ifAbsent && await _context.os.statFile(path) == null) return;
    String? actual;
    try {
      actual = await _etagAt(path);
    } on FileSystemException catch (error, stack) {
      // The body is there whatever its metadata file says. An etag needs that
      // file.
      if (!ifAbsent) Error.throwWithStackTrace(error, stack);
    }
    if (!ifAbsent && actual == ifMatch) return;
    throw PreconditionFailedError(
      _paths.keyOfPath(path),
      expected: ifMatch,
      actual: actual,
    );
  }

  /// Writes [sidecar] to [sidecarPath] the way a body is written: a temp,
  /// flushed, renamed over, and [folders] flushed: the leaf for a body's
  /// commit, the chain for a metadata change. The temp joins [temps] so
  /// a failure can remove it. When [bodyTemp] is given it is flushed in the
  /// same call as the sidecar's temp. When [modified] is given the sidecar has
  /// that time from the moment it is in place.
  Future<void> commitSidecar(
    MayChange change,
    String sidecarPath,
    Sidecar sidecar,
    List<String> temps, {
    String? bodyTemp,
    required List<String> folders,
    DateTime? modified,
  }) async {
    await _owners.take();
    final temp = _owners.tempBeside(sidecarPath);
    temps.add(temp);
    await change.os.writeFile(temp, Uint8List.fromList(sidecar.encode()));
    if (modified != null) await change.os.setModified(temp, modified);
    // The body temp and the sidecar temp must both be on disk before either
    // rename publishes them; one flush carries both so Windows spends one
    // device flush on the pair.
    await _context.os.flush(
      files: [if (bodyTemp != null) bodyTemp, temp],
      folders: const [],
      level: _context.durability,
    );
    await change.os.renameOver(temp, sidecarPath);
    await _context.os.flush(
      files: const [],
      folders: folders,
      level: _context.durability,
    );
  }

  /// Removes the temps of a commit that failed. A caller with no proof that
  /// the store may change passes null, and the temps stay for the sweep.
  Future<void> removeTemps(MayChange? change, List<String> temps) async {
    if (change == null) return;
    for (final temp in temps) {
      try {
        await change.os.deleteFile(temp);
      } on FileSystemException {
        // The failure being reported is the write's; a temp that cannot be
        // removed now is removed by the sweep at the next open.
      }
    }
  }

  /// What a sidecar names a body with [facts] by.
  ///
  /// [was] is the identity the body had in the record this one replaces. While
  /// it names the same body, by size and time, the fields of it that this build
  /// does not know are kept; for another body they go with it.
  BodyIdentity identityOf(FileFacts facts, {int? crc32, BodyIdentity? was}) {
    final modified = facts.modified.microsecondsSinceEpoch;
    return BodyIdentity(
      size: facts.size,
      modified: modified,
      crc32: crc32,
      carried: was != null && was.matches(facts.size, modified)
          ? was.carried
          : Carried.none,
    );
  }

  /// The CRC-32 the committed bytes of [entry]'s body have, whatever time the
  /// disk now gives that body. It answers "which checksum did the commit that
  /// wrote this entry record?", so a commit that walks no bytes carries it, and
  /// the read rule checks against it. Compare [crcIfSame], which answers a
  /// different question.
  int? committedCrc(SidecarEntry entry) => entry.body?.crc32;

  /// The CRC-32 of the file on disk now, when the entry names the body with
  /// [facts] by its size and time, which needs no read of the bytes. Null when
  /// the entry names another body. Compare [committedCrc], which answers
  /// which checksum was committed, whatever the body's time.
  int? crcIfSame(SidecarEntry entry, FileFacts facts) {
    final body = entry.body;
    if (body == null) return null;
    return body.matches(facts.size, facts.modified.microsecondsSinceEpoch)
        ? body.crc32
        : null;
  }

  /// The CRC-32 a copy of the body with [facts] is stored with, when the entry
  /// names one. The time is not asked: a restore may have changed it. A checksum
  /// taken from the copied bytes instead would call a damaged copy whole. Null
  /// when the entry has none, or names a body of another size.
  int? crcOfCopy(SidecarEntry entry, FileFacts facts) =>
      entry.body?.size == facts.size ? entry.body?.crc32 : null;

  /// Whether two stats are of one body: every commit gives its body a
  /// modification time no other commit of the bucket has.
  bool sameBody(FileFacts a, FileFacts b) =>
      a.size == b.size &&
      a.modified.microsecondsSinceEpoch == b.modified.microsecondsSinceEpoch;

  /// The CRC-32s that the sidecar at [path] commits for the body with [facts]:
  /// the current body's and, when a replace was prepared, the previous body's,
  /// each with the size that body had, whatever time either body has now.
  ///
  /// None when the entry of that body holds no checksum: the one beside it is
  /// of other bytes, those that a write replaced, or those of a write that a
  /// crash cut before its body was in place.
  Future<List<({int size, int crc})>> committedCrcsAt(
    String path,
    FileFacts facts,
  ) async {
    final sidecarPath = _paths.sidecarOf(path);
    if (!await _context.os.fileExists(sidecarPath)) return const [];
    final Sidecar? sidecar;
    try {
      sidecar = Sidecar.parse(await _context.os.readFile(sidecarPath));
    } on FileSystemException {
      return const [];
    }
    if (sidecar == null) return const [];
    final entry = sidecar.resolve(
      size: facts.size,
      modified: facts.modified.microsecondsSinceEpoch,
    );
    if (committedCrc(entry) == null) return const [];
    return [
      for (final body in [sidecar.current.body, sidecar.previous?.body])
        if (body case BodyIdentity(:final size, crc32: final crc?))
          (size: size, crc: crc),
    ];
  }

  /// What `head` answers for the object [key] at [path] whose body is [stat]:
  /// one sidecar read. [sidecarListed] is as [readEntry] takes it.
  Future<ObjectInfo> infoOf(
    String key,
    String path,
    FileFacts stat, {
    bool? sidecarListed,
  }) async {
    final (:entry, :sidecarModified, carried: _, :damaged, raw: _) =
        await readEntry(path, stat, sidecarListed: sidecarListed);
    if (damaged) _tellOfDamage(key);
    final etag = etagOf(stat, entry, sidecarModified);
    // The record is of this body when it names one of this size. The time is
    // not asked: a restore from a backup keeps sizes and may not keep times.
    if (entry.body?.size == stat.size) {
      return ObjectInfo(
        key: key,
        size: stat.size,
        storedBytes: stat.size,
        contentType: entry.contentType,
        metadata: entry.metadata,
        lastModified: stat.modified.toUtc(),
        encrypted: false,
        etag: etag,
        agedFrom: entry.agedFrom,
      );
    }
    return UnboundObjectInfo(
      key: key,
      size: stat.size,
      storedBytes: stat.size,
      contentType: entry.contentType,
      metadata: entry.metadata,
      lastModified: stat.modified.toUtc(),
      encrypted: false,
      etag: etag,
      agedFrom: entry.agedFrom,
      damaged: damaged,
      namesAnotherBody: entry.body != null,
      tellStale: () => _tellOfStale(key),
    );
  }

  /// Whether [_tellOfStale] has told.
  bool _toldOfStale = false;

  /// Tells `onNotice`, once per instance, that the metadata of [key] is an
  /// earlier object's.
  void _tellOfStale(String key) {
    final notice = _context.onNotice;
    if (_toldOfStale || notice == null) return;
    _toldOfStale = true;
    tell(
      () => notice(
        StorageNotice(
          'cellar: the metadata of "$key" in the bucket at '
          '${_context.os.systemPath(_context.baseDir)} was written for an '
          "earlier object: its content type and metadata may be that object's, "
          'until the key is written again. Other objects may be in the same state',
        ),
      ),
    );
  }

  /// Whether [_tellOfDamage] has told.
  bool _toldOfDamage = false;

  /// Tells `onNotice`, once per instance, that the metadata file of [key]
  /// cannot be read.
  void _tellOfDamage(String key) {
    final notice = _context.onNotice;
    if (_toldOfDamage || notice == null) return;
    _toldOfDamage = true;
    tell(
      () => notice(
        StorageNotice(
          'cellar: the metadata file of "$key" in the bucket at '
          '${_context.os.systemPath(_context.baseDir)} is damaged: the object '
          'has no content type and no metadata until it is written again. '
          'Other objects may be in the same state',
        ),
      ),
    );
  }

  /// The content type and metadata of the body at [path], which has [facts];
  /// the caller took them just now. A sidecar that is absent or is not a JSON
  /// object says nothing, and is left where it is: the next write of the key
  /// replaces it. `damaged` tells the second from the first.
  ///
  /// The entry's body is the identity the sidecar gave the answer by: the
  /// body's own when it matched, else the current entry's. The returned
  /// `carried` is the top-level fields of the sidecar's record that this build
  /// does not know. It also answers the modification time of the sidecar it
  /// read, in microseconds since the epoch, null when there is none.
  /// `raw` is the content of that sidecar.
  ///
  /// [sidecarListed] says whether the folder listing showed the sidecar: false
  /// means it did not, and the sidecar is not read; null and true read it.
  ///
  /// A sidecar with a rev describing the body gives the rev etag, which needs
  /// no stat. Only the weak etag needs the sidecar's time, and then the time is
  /// stated after the bytes are read, and the bytes are read again: when the
  /// second read differs from the first, a sidecar was replaced in between, and
  /// the entry starts again. That keeps the time and the entry's metadata from
  /// two different sidecars. A bounded number of rounds, then a `Contended`
  /// that the read's caller answers (`CommitGate.readingPair`).
  Future<
    ({
      SidecarEntry entry,
      int? sidecarModified,
      Carried carried,
      bool damaged,
      Uint8List? raw,
    })
  >
  readEntry(String path, FileFacts facts, {bool? sidecarListed}) async {
    if (sidecarListed == false) {
      return (
        entry: SidecarEntry.none,
        sidecarModified: null,
        carried: Carried.none,
        damaged: false,
        raw: null,
      );
    }
    final sidecarPath = _paths.sidecarOf(path);
    for (var round = 1; ; round++) {
      final raw = await _readSidecarOnce(sidecarPath);
      if (raw == null) {
        return (
          entry: SidecarEntry.none,
          sidecarModified: null,
          carried: Carried.none,
          damaged: false,
          raw: null,
        );
      }
      // A read that comes back short does not parse, and would count as no
      // sidecar: the whole file is read once before that is believed.
      final sidecar = Sidecar.parse(raw) ?? await _parseWhole(sidecarPath);
      final entry = sidecar == null
          ? SidecarEntry.none
          : sidecar.resolve(
              size: facts.size,
              modified: facts.modified.microsecondsSinceEpoch,
            );
      // The fields of the sidecar's top-level record that this build does
      // not know, whoever its current entry is.
      final carried = sidecar?.current.carried ?? Carried.none;
      final describes =
          entry.rev != null &&
          (entry.body?.matches(
                facts.size,
                facts.modified.microsecondsSinceEpoch,
              ) ??
              false);
      if (describes) {
        return (
          entry: entry,
          sidecarModified: null,
          carried: carried,
          damaged: false,
          raw: raw,
        );
      }
      final sidecarModified = (await _context.os.statFile(sidecarPath))
          ?.modified
          .microsecondsSinceEpoch;
      final again = await _readSidecarOnce(sidecarPath);
      if (again != null && sameBytes(raw, again)) {
        return (
          entry: entry,
          sidecarModified: sidecarModified,
          carried: carried,
          damaged: sidecar == null,
          raw: raw,
        );
      }
      if (round == weakRounds) {
        throw Contended(
          _paths.keyOfPath(path),
          'the sidecar changed in each of $weakRounds reads of its time',
        );
      }
    }
  }

  /// The sidecar's bytes, or null when there is none. One call of up to
  /// [_sidecarHead] bytes; a file that fills it is longer, and is read whole.
  Future<Uint8List?> _readSidecarOnce(String path) async {
    try {
      final head = await _context.os.readFilePrefix(path, max: _sidecarHead);
      return head.length < _sidecarHead
          ? head
          : await _context.os.readFile(path);
    } on FileSystemException catch (error, stack) {
      if (await _context.os.fileExists(path)) {
        Error.throwWithStackTrace(error, stack);
      }
      return null;
    }
  }

  /// The sidecar at [path] parsed from the whole file, or null when it is
  /// gone or does not parse.
  Future<Sidecar?> _parseWhole(String path) async {
    try {
      return Sidecar.parse(await _context.os.readFile(path));
    } on FileSystemException catch (error, stack) {
      if (await _context.os.fileExists(path)) {
        Error.throwWithStackTrace(error, stack);
      }
      return null;
    }
  }

  /// Whether two files read the same.
  static bool sameBytes(Uint8List a, Uint8List b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  /// How many times a weak etag's sidecar is read before a replace in between
  /// is an error.
  static const int weakRounds = 3;

  static const int _sidecarHead = 4096;

  /// The CRC-32 of the file at [path], read whole.
  Future<int> crcOf(String path) async {
    final crc = Crc32();
    await for (final chunk in _context.os.openRead(path)) {
      crc.add(chunk);
    }
    return crc.value;
  }

  /// The entry of the object a commit replaces, which the new sidecar keeps as
  /// `previous` for a crash before the body is in place. A sidecar the system
  /// does not let be read has none to keep: the object is damaged, and the
  /// write that heals its key goes on. The commit renames over that same file,
  /// so it fails when the file is held only for now.
  Future<SidecarEntry> replacedEntry(String path, FileFacts facts) async {
    try {
      return (await readEntry(path, facts)).entry;
    } on FileSystemException {
      return SidecarEntry.none;
    }
  }
}
