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
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/format/record_check.dart' show Carried;
import 'package:cellar/src/foundation/rev.dart';
import 'package:cellar/src/rules/key_validation.dart' as keys;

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

  /// What `FileSystemBackend.stamp` does.
  Future<void> stamp(
    String key, {
    required DateTime agedFrom,
    required String ifMatch,
  }) async {
    _context.checkNotDisposed();
    final path = _paths.file(key);
    await _gate.queue.run(
      path,
      () => _opening.writing(
        key,
        () => _gate.changing(
          _ownFiles.stripesOf(key),
          ifAbsent: () => throw PreconditionFailedError(key, expected: ifMatch),
          (change) async {
            if (OwnFiles.mayBe(key)) await _ownFiles.refuse(key);
            final facts = await _opening.reading(
              key,
              () => _context.os.statFile(path),
            );
            if (facts == null) {
              throw PreconditionFailedError(key, expected: ifMatch);
            }
            final seen = await _opening.reading(
              key,
              () => _pairs.readEntry(path, facts),
            );
            final entry = seen.entry;
            final etag = _pairs.etagOf(facts, entry, seen.sidecarModified);
            if (etag != ifMatch) {
              throw PreconditionFailedError(
                key,
                expected: ifMatch,
                actual: etag,
              );
            }
            // A stamp would be a whole record that no longer says the old one
            // is lost, and the layers above judge the object by that.
            if (seen.damaged) return;
            final sidecarPath = _paths.sidecarOf(path);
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
                change,
                sidecarPath,
                Sidecar(
                  current: SidecarEntry(
                    contentType: entry.contentType,
                    metadata: entry.metadata,
                    body: entry.body,
                    rev: entry.rev,
                    agedFrom: agedFrom.toUtc(),
                    carried: seen.carried,
                  ),
                ),
                temps,
                folders: [parentOf(sidecarPath)],
                modified: revNamesBody
                    ? null
                    : DateTime.fromMicrosecondsSinceEpoch(
                        seen.sidecarModified ?? 0,
                        isUtc: true,
                      ),
              );
            } catch (error, stack) {
              await _pairs.removeTemps(change, temps);
              Error.throwWithStackTrace(error, stack);
            }
          },
        ),
      ),
    );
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
