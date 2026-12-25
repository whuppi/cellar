import 'dart:async';

import 'package:cellar/src/backends/file_system/store/commit_gate.dart';
import 'package:cellar/src/backends/file_system/store/object_commit.dart';
import 'package:cellar/src/backends/file_system/store/object_pairs.dart';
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
    required this._owners,
    required this._pairs,
    required this._paths,
  });
  final ObjectCommit _commits;
  final StoreContext _context;
  final CommitGate _gate;
  final StoreOpening _opening;
  final Owners _owners;
  final ObjectPairs _pairs;
  final StorePaths _paths;

  /// What `FileSystemBackend.copy` does.
  Future<void> copy(String sourceKey, String destKey) async {
    _context.checkNotDisposed();
    final dest = _paths.file(destKey);
    final source = _paths.file(sourceKey);
    final (sourceFacts, entry) = await _opening.reading(
      sourceKey,
      () => _gate.readingPair(sourceKey, () async {
        final sourceFacts = await _context.os.statFile(source);
        if (sourceFacts == null) throw ObjectNotFoundError(sourceKey);
        final read = await _pairs.readEntry(source, sourceFacts);
        return (sourceFacts, read.entry);
      }, ifAbsent: () => throw ObjectNotFoundError(sourceKey)),
    );
    final sourceCrc = _pairs.crcIfSame(entry, sourceFacts);
    await _opening.writing(destKey, () async {
      await _commits.replace(
        dest,
        FilledBody((temp, {required wantCrc}) async {
          await _pairs.copyBody(
            source,
            sourceKey,
            temp,
            (await _gate.mayFill()).os.copyFile,
          );
          // The operating system copied the bytes: only a bucket that keeps a
          // checksum takes one.
          if (!_context.checksum) return null;
          if (sourceCrc != null) {
            // The checksum is the source body's only while the source is still
            // that body; a source replaced since the entry was read may have
            // been copied whole after it.
            final now = await _context.os.statFile(source);
            if (now != null && _pairs.sameBody(now, sourceFacts)) {
              return sourceCrc;
            }
          }
          return _pairs.crcOf(temp);
        }),
        contentType: entry.contentType,
        metadata: entry.metadata,
      );
    });
  }

  /// What `FileSystemBackend.move` does.
  Future<void> move(String sourceKey, String destKey) async {
    _context.checkNotDisposed();
    final source = _paths.file(sourceKey);
    final dest = _paths.file(destKey);
    await _opening.writing(
      destKey,
      () => _gate.queue.runAll(
        [source, dest],
        () => _gate.changing(
          {_gate.stripeOf(sourceKey), _gate.stripeOf(destKey)},
          ifAbsent: () => throw ObjectNotFoundError(sourceKey),
          (change) async {
            final (facts, entry, sourceCarried) = await _opening.reading(
              sourceKey,
              () async {
                final sourceFacts = await _context.os.statFile(source);
                if (sourceFacts == null) throw ObjectNotFoundError(sourceKey);
                final read = await _pairs.readEntry(source, sourceFacts);
                return (sourceFacts, read.entry, read.carried);
              },
            );
            await _opening.ensureFormatMark();
            if (await _commits.createFolderOf(dest)) {
              _opening.forget();
              await _owners.forget();
              await _opening.ensureFormatMark();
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
              metadata: entry.metadata,
              reportChanges: true,
              agedFrom: entry.agedFrom,
              incomingCarried: sourceCarried,
            );
          },
        ),
      ),
    );
  }
}
