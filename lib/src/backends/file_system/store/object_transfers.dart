import 'dart:async';

import 'package:cellar/src/backends/file_system/store/commit_gate.dart';
import 'package:cellar/src/backends/file_system/store/filled_body.dart';
import 'package:cellar/src/backends/file_system/store/name_conflicts.dart';
import 'package:cellar/src/backends/file_system/store/object_commit.dart';
import 'package:cellar/src/backends/file_system/store/object_pairs.dart';
import 'package:cellar/src/backends/file_system/store/own_files.dart';
import 'package:cellar/src/backends/file_system/store/owners.dart';
import 'package:cellar/src/backends/file_system/store/store_context.dart';
import 'package:cellar/src/backends/file_system/store/store_opening.dart';
import 'package:cellar/src/backends/file_system/store/store_paths.dart';
import 'package:cellar/src/contract/errors.dart';

/// Copies and moves an object.
final class ObjectTransfers {
  /// Made once by the backend, after the parts it works with.
  ObjectTransfers({
    required this._commits,
    required this._context,
    required this._gate,
    required this._opening,
    required this._ownFiles,
    required this._owners,
    required this._pairs,
    required this._paths,
  });
  final ObjectCommit _commits;
  final StoreContext _context;
  final CommitGate _gate;
  final StoreOpening _opening;
  final OwnFiles _ownFiles;
  final Owners _owners;
  final ObjectPairs _pairs;
  final StorePaths _paths;

  /// What `FileSystemBackend.copy` does. The source is read, its body copied,
  /// and the source checked again: a source committed in between gives a
  /// destination of the other commit's bytes and metadata, never a mix, so the
  /// copy is made again from a new read, at most [_copyAttempts] times.
  Future<void> copy(String sourceKey, String destKey) async {
    _context.checkNotDisposed();
    final dest = _paths.newFile(destKey);
    final source = _paths.file(sourceKey);
    for (var attempt = 1; ; attempt++) {
      final (sourceFacts, entry) = await _opening.reading(
        sourceKey,
        () => _gate.readingPair(sourceKey, () async {
          if (OwnFiles.mayBe(sourceKey)) await _ownFiles.refuse(sourceKey);
          final sourceFacts = await _context.os.statFile(source);
          if (sourceFacts == null) throw ObjectNotFoundError(sourceKey);
          final read = await _pairs.readEntry(source, sourceFacts);
          return (sourceFacts, read.entry);
        }, ifAbsent: () => throw ObjectNotFoundError(sourceKey)),
      );
      final sourceCrc = _pairs.crcOfCopy(entry, sourceFacts);
      try {
        await _opening.writing(destKey, () async {
          await _commits.replace(
            dest,
            FilledBody((fill, temp, {required wantCrc}) async {
              await _pairs.copyBody(source, sourceKey, temp, fill.os.copyFile);
              final now = await _context.os.statFile(source);
              if (now == null) throw ObjectNotFoundError(sourceKey);
              if (!_pairs.sameBody(now, sourceFacts)) {
                throw const _SourceMoved();
              }
              // The operating system copied the bytes: only a bucket that keeps a
              // checksum takes one.
              if (!_context.checksum) return null;
              if (sourceCrc != null) return sourceCrc;
              return _pairs.crcOf(temp);
            }),
            contentType: entry.contentType,
            metadata: entry.metadata,
          );
        });
        return;
      } on _SourceMoved {
        if (attempt == _copyAttempts) {
          throw WriteBusyError(
            destKey,
            cause: 'the source changed during every copy of it',
          );
        }
      }
    }
  }

  /// What `FileSystemBackend.move` does, and
  /// `FileSystemBackend.moveRewritingMetadata`: the destination's record holds
  /// what [rewrite] answers for the source's metadata.
  Future<void> moveRewritingMetadata(
    String sourceKey,
    String destKey,
    Map<String, String> Function(Map<String, String> sourceMetadata) rewrite,
  ) async {
    _context.checkNotDisposed();
    final source = _paths.file(sourceKey);
    if (sourceKey == destKey) {
      await _opening.reading(sourceKey, () async {
        if (OwnFiles.mayBe(sourceKey)) await _ownFiles.refuse(sourceKey);
        if (await _context.os.fileExists(source)) return;
        await _gate.checkEpoch();
        throw ObjectNotFoundError(sourceKey);
      });
      return;
    }
    final dest = _paths.newFile(destKey);
    await _opening.writing(
      destKey,
      () => _gate.queue.runAll([source, dest], () async {
        // The lock files of the two keys, and those of all keys from the moment
        // another key's work in progress stands in the way.
        var stripes = {
          ..._ownFiles.stripesOf(sourceKey),
          _gate.stripeOf(destKey),
        };
        for (var round = 1; ; round++) {
          try {
            if (await _moveLocked(
              source,
              sourceKey,
              dest,
              destKey,
              rewrite,
              stripes,
            )) {
              return;
            }
          } on UnfinishedInTheWay {
            stripes = CommitGate.keyStripes;
          } on FolderTaken catch (taken) {
            if (round >= NameConflicts.rounds) {
              Error.throwWithStackTrace(taken.error, taken.stack);
            }
          }
        }
      }),
    );
  }

  /// One try of [moveRewritingMetadata], whose caller holds the queue for both
  /// paths. Answers false when the store lost its mark, or its folder, after the
  /// locks were chosen: the next try takes the volume lock with the keys' and
  /// looks at the source again.
  Future<bool> _moveLocked(
    String source,
    String sourceKey,
    String dest,
    String destKey,
    Map<String, String> Function(Map<String, String> sourceMetadata) rewrite,
    Set<int> stripes,
  ) => _gate.changing(
    {...stripes, if (!_opening.formatMarked) CommitGate.volumeStripe},
    ifAbsent: () => throw ObjectNotFoundError(sourceKey),
    (change) async {
      final (facts, entry, sourceCarried, raw) = await _opening.reading(
        sourceKey,
        () async {
          if (OwnFiles.mayBe(sourceKey)) await _ownFiles.refuse(sourceKey);
          final sourceFacts = await _context.os.statFile(source);
          if (sourceFacts == null) throw ObjectNotFoundError(sourceKey);
          final read = await _pairs.readEntry(source, sourceFacts);
          return (sourceFacts, read.entry, read.carried, read.raw);
        },
      );
      // Before the first change: a rewrite that throws leaves the disk as it
      // was.
      final metadata = rewrite(entry.metadata);
      if (!await _opening.ensureFormatMark(held: change)) return false;
      if (await _commits.folders.create(dest, held: change)) {
        _opening.forget();
        await _owners.forget();
        return false;
      }
      await _commits.commitLocked(
        change,
        dest,
        bodyPath: source,
        movedFacts: facts,
        crc: _pairs.committedCrc(entry),
        moved: true,
        temps: [],
        contentType: entry.contentType,
        metadata: metadata,
        reportChanges: true,
        agedFrom: entry.agedFrom,
        incomingCarried: sourceCarried,
        movedBody: entry.body,
        movedSidecar: raw,
      );
      return true;
    },
  );
}

/// How many times a copy reads its source again when the source changes under
/// it.
const int _copyAttempts = 3;

/// The source changed between its read and the copy of its body.
final class _SourceMoved implements Exception {
  const _SourceMoved();
}
