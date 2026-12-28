import 'dart:async';

import 'package:cellar/src/backends/file_system/file_system_paths.dart'
    show parentOf;
import 'package:cellar/src/backends/file_system/format/sidecar.dart';
import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/store/commit_clock.dart';
import 'package:cellar/src/backends/file_system/store/commit_gate.dart';
import 'package:cellar/src/backends/file_system/store/object_pairs.dart';
import 'package:cellar/src/backends/file_system/store/own_files.dart';
import 'package:cellar/src/backends/file_system/store/store_context.dart';
import 'package:cellar/src/backends/file_system/store/store_flush.dart';
import 'package:cellar/src/backends/file_system/store/store_opening.dart';
import 'package:cellar/src/backends/file_system/store/store_paths.dart';
import 'package:cellar/src/contract/durability.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/format/record_check.dart' show Carried;
import 'package:cellar/src/foundation/rev.dart';
import 'package:cellar/src/rules/key_validation.dart' as keys;
import 'package:cellar/src/rules/reserved_metadata.dart';

/// Changes what is kept beside a body: its metadata and its age stamp.
final class ObjectMetadata {
  /// Made once by the backend, after the parts it works with.
  ObjectMetadata({
    required this._clock,
    required this._context,
    required this._flusher,
    required this._gate,
    required this._opening,
    required this._ownFiles,
    required this._pairs,
    required this._paths,
  });
  final CommitClock _clock;
  final StoreContext _context;
  final StoreFlush _flusher;
  final CommitGate _gate;
  final StoreOpening _opening;
  final OwnFiles _ownFiles;
  final ObjectPairs _pairs;
  final StorePaths _paths;

  /// What `FileSystemBackend.replaceMetadata` does.
  Future<void> replace(
    String key, {
    String? contentType,
    Map<String, String> metadata = const {},
    String? ifMatch,
  }) async {
    _context.checkNotDisposed();
    final path = _paths.file(key);
    await _gate.queue.run(
      path,
      () => _opening.writing(
        key,
        () => _gate.changing(
          _ownFiles.stripesOf(key),
          ifAbsent: () => throw ifMatch == null
              ? ObjectNotFoundError(key)
              : PreconditionFailedError(key, expected: ifMatch),
          (change) async {
            if (OwnFiles.mayBe(key)) await _ownFiles.refuse(key);
            // Before anything else: a missing object under a condition is a
            // failed condition, never a missing file.
            await _pairs.checkCondition(
              path,
              ifAbsent: false,
              ifMatch: ifMatch,
            );
            final facts = await _opening.reading(
              key,
              () => _context.os.statFile(path),
            );
            if (facts == null) throw ObjectNotFoundError(key);
            await _replaceMetadata(
              change,
              path,
              facts,
              contentType: contentType,
              metadata: metadata,
            );
          },
        ),
      ),
    );
  }

  /// What `stamp` of the stamper of `FileSystemBackend` does.
  Future<void> stamp(
    String key, {
    required DateTime agedFrom,
    required String ifMatch,
  }) => _restate(
    key,
    ifMatch: ifMatch,
    durable: false,
    onDamaged: null,
    change: (entry) => (metadata: entry.metadata, agedFrom: agedFrom.toUtc()),
  );

  /// What `stampCellarNames` of the stamper of `FileSystemBackend` does.
  Future<void> stampCellarNames(
    String key,
    Map<String, String> Function(Map<String, String> metadata) rewrite, {
    required String? ifMatch,
    required bool durable,
  }) => _restate(
    key,
    ifMatch: ifMatch,
    durable: durable,
    // A caller that rewrites a name must not take a lost record for a rewritten
    // one.
    onDamaged: () => throw CorruptedObjectError(
      key,
      cause: 'the metadata file cannot be read',
    ),
    change: (entry) {
      final kept = withoutCellarNames(entry.metadata);
      final metadata = rewrite(entry.metadata);
      final answered = withoutCellarNames(metadata);
      if (answered.length != kept.length ||
          kept.entries.any((name) => answered[name.key] != name.value)) {
        throw StateError(
          'A stamp of cellar\'s own names changed another name of "$key"',
        );
      }
      return (metadata: metadata, agedFrom: entry.agedFrom);
    },
  );

  /// Writes the record of the object at [key] again with what [change] answers
  /// for it, and keeps its rev, its body's identity and with them its etag.
  /// What [change] throws leaves the record as it was.
  ///
  /// A damaged record is never written: [onDamaged] throws for it before any
  /// condition is judged, and with none the call ends with nothing changed.
  ///
  /// With [durable] the record is on the media when this returns, whatever the
  /// bucket's level, except on a volume that has no full flush.
  Future<void> _restate(
    String key, {
    required String? ifMatch,
    required bool durable,
    required Never Function()? onDamaged,
    required ({Map<String, String> metadata, DateTime? agedFrom}) Function(
      SidecarEntry entry,
    )
    change,
  }) async {
    _context.checkNotDisposed();
    final path = _paths.file(key);
    Never absent() => throw ifMatch == null
        ? ObjectNotFoundError(key)
        : PreconditionFailedError(key, expected: ifMatch);
    await _gate.queue.run(
      path,
      () => _opening.writing(
        key,
        () => _gate.changing(_ownFiles.stripesOf(key), ifAbsent: absent, (
          held,
        ) async {
          if (OwnFiles.mayBe(key)) await _ownFiles.refuse(key);
          final facts = await _opening.reading(
            key,
            () => _context.os.statFile(path),
          );
          if (facts == null) absent();
          final seen = await _opening.reading(
            key,
            () => _pairs.readEntry(path, facts),
          );
          if (seen.damaged) onDamaged?.call();
          final entry = seen.entry;
          final etag = _pairs.etagOf(facts, entry, seen.sidecarModified);
          if (ifMatch != null && etag != ifMatch) {
            throw PreconditionFailedError(key, expected: ifMatch, actual: etag);
          }
          // A stamp would be a whole record that no longer says the old one
          // is lost, and the layers above judge the object by that.
          if (seen.damaged) return;
          final next = change(entry);
          final sidecarPath = _paths.sidecarOf(path);
          final folder = parentOf(sidecarPath);
          final folders = durable ? _flusher.chainOf(folder) : [folder];
          // An etag that is no rev of this body is made of the two files'
          // times, so the sidecar keeps the time it had: the object has no
          // rev, or its rev is of a body that was changed from outside.
          final revNamesBody =
              entry.rev != null &&
              (entry.body?.matches(
                    facts.size,
                    facts.modified.microsecondsSinceEpoch,
                  ) ??
                  false);
          final temps = <String>[];
          try {
            await _pairs.commitSidecar(
              held,
              sidecarPath,
              Sidecar(
                current: SidecarEntry(
                  contentType: entry.contentType,
                  metadata: next.metadata,
                  body: entry.body,
                  rev: entry.rev,
                  agedFrom: next.agedFrom,
                  carried: seen.carried,
                ),
              ),
              temps,
              folders: folders,
              modified: revNamesBody
                  ? null
                  : DateTime.fromMicrosecondsSinceEpoch(
                      seen.sidecarModified ?? 0,
                      isUtc: true,
                    ),
            );
            if (durable) await _reachMedia(folders);
          } catch (error, stack) {
            await _pairs.removeTemps(held, temps);
            Error.throwWithStackTrace(error, stack);
          }
        }),
      ),
    );
  }

  /// Puts a commit whose files and [folders] were flushed at the bucket's level
  /// on the media. It is there already at `strict`, and where a flush puts what
  /// it flushes on the disk. Where a flush only orders, one full flush carries
  /// everything flushed on the device before it.
  Future<void> _reachMedia(List<String> folders) async {
    if (_context.durability == Durability.strict) return;
    if (await _context.os.keepsOrder(_context.baseDir, then: null)) return;
    await _flusher.foldersInFull(folders.toSet());
  }

  /// Commits a sidecar for the body at [path], which has [facts], giving it
  /// [contentType] and [metadata]; the sidecar names no previous object. A
  /// call with neither still writes one, since the sidecar holds the rev.
  Future<void> _replaceMetadata(
    MayChange change,
    String path,
    FileFacts facts, {
    required String? contentType,
    required Map<String, String> metadata,
  }) async {
    final sidecarPath = _paths.sidecarOf(path);
    final hadSidecar = await _context.os.fileExists(sidecarPath);
    final read = hadSidecar ? await _pairs.readEntry(path, facts) : null;
    final current = read?.entry ?? SidecarEntry.none;
    // A metadata change is a commit: it counts, and it writes a sidecar with a
    // new rev. A sidecar is never removed here, even for an object with no
    // metadata left.
    await _clock.count(
      change,
      counts: !keys.isStateKey(_paths.keyOfPath(path)),
    );
    final temps = <String>[];
    try {
      await _pairs.commitSidecar(
        change,
        sidecarPath,
        Sidecar(
          current: SidecarEntry(
            contentType: contentType,
            metadata: metadata,
            body: _pairs.identityOf(
              facts,
              crc32: _pairs.committedCrc(current),
              was: current.body,
            ),
            rev: newRev(),
            agedFrom: current.agedFrom,
            carried: read?.carried ?? Carried.none,
          ),
        ),
        temps,
        folders: _flusher.chainOf(parentOf(path)),
      );
    } catch (error, stack) {
      await _pairs.removeTemps(change, temps);
      Error.throwWithStackTrace(error, stack);
    }
  }
}
