import 'dart:async';
import 'dart:io' show FileSystemException;
import 'dart:math' show min;
import 'dart:typed_data';

import 'package:cellar/src/foundation/callbacks.dart';
import 'package:cellar/src/backends/file_system/file_system_paths.dart'
    show parentOf;
import 'package:cellar/src/backends/file_system/format/sidecar.dart';
import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/store/backup_setting.dart';
import 'package:cellar/src/backends/file_system/format/file_system_ladder.dart'
    show isCellarOwnedSidecar;
import 'package:cellar/src/backends/file_system/store/body_times.dart';
import 'package:cellar/src/backends/file_system/store/commit_clock.dart';
import 'package:cellar/src/backends/file_system/store/commit_gate.dart';
import 'package:cellar/src/backends/file_system/store/filled_body.dart';
import 'package:cellar/src/backends/file_system/store/key_folders.dart';
import 'package:cellar/src/backends/file_system/store/name_conflicts.dart';
import 'package:cellar/src/backends/file_system/store/object_pairs.dart';
import 'package:cellar/src/backends/file_system/store/owners.dart';
import 'package:cellar/src/backends/file_system/store/store_context.dart';
import 'package:cellar/src/backends/file_system/store/store_flush.dart';
import 'package:cellar/src/backends/file_system/store/store_opening.dart';
import 'package:cellar/src/backends/file_system/store/store_paths.dart';
import 'package:cellar/src/contract/durability.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/write_options.dart';
import 'package:cellar/src/format/record_check.dart' show Carried;
import 'package:cellar/src/foundation/crc32.dart';
import 'package:cellar/src/foundation/rev.dart';
import 'package:cellar/src/rules/encryption_asked.dart';
import 'package:cellar/src/rules/key_validation.dart' as keys;
import 'package:cellar/src/rules/write_conditions.dart';

/// Replaces an object: fills a temp, and commits it with its sidecar.
final class ObjectCommit {
  /// Made once by the backend, after the parts it works with.
  ObjectCommit({
    required this._backup,
    required this._clock,
    required this._conflicts,
    required this._context,
    required this._flusher,
    required this._gate,
    required this._opening,
    required this._owners,
    required this._pairs,
    required this._paths,
  });
  final BackupSetting _backup;
  final CommitClock _clock;
  final NameConflicts _conflicts;
  final StoreContext _context;
  final StoreFlush _flusher;
  final CommitGate _gate;
  final StoreOpening _opening;
  final Owners _owners;
  final ObjectPairs _pairs;
  final StorePaths _paths;

  late final BodyTimes _times = BodyTimes(context: _context, pairs: _pairs);

  /// Makes the folders of the keys this commits.
  late final KeyFolders folders = KeyFolders(
    context: _context,
    conflicts: _conflicts,
    flusher: _flusher,
    gate: _gate,
    opening: _opening,
    owners: _owners,
  );

  /// Replaces the object at [path] with [body], and gives the new object
  /// [contentType] and [metadata]. It is the one way a body is replaced, so a
  /// body never lands without its sidecar. The call returns only when the new
  /// object is stored to the bucket's [StoreContext.durability]. The folder of
  /// [path] is created first, and the commit flushes its chain last
  /// ([StoreFlush.chainOf]).
  ///
  /// The body is either bytes a [FilledBody] writes into a temp beside [path],
  /// or, for `ObjectTransfers.move`, the file of an existing object that is
  /// renamed in. The order is what lets `ObjectReads.head` tell old from new
  /// after a crash:
  ///
  /// 1. a filled body is written into its temp, its size and modification
  ///    time final before the rename, and holds no key while it fills; its
  ///    flush waits for the sidecar's temp so one call carries both; a moved
  ///    body is not touched, its bytes are not new, and the destination's
  ///    chain is flushed, since the rename removes the source name. Steps
  ///    2 to 5 run in the queue for [path] ([_commitObject]): two writes of
  ///    one key commit one after the other, each whole, and the last to commit
  ///    wins;
  /// 2. a sidecar is committed (temp, one flush that carries the filled
  ///    body's temp too, rename, folder flush) that names the body's identity
  ///    as current and the identity of the body now at [path] as previous,
  ///    with the metadata of each;
  /// 3. the body file is renamed over [path]: the one commit point;
  /// 4. a moved body's source name that is still there and names the moved
  ///    file (a crash had left two names, and a rename between them does
  ///    nothing) is removed, and the folders are flushed, the source's
  ///    included; a different file at the source name is another writer's and
  ///    stays;
  /// 5. the sidecar of a moved body's source is deleted, unless a different
  ///    file holds that name. It needs no flush: with or without the delete,
  ///    the reader answers the same. A damaged one does at `strict`, since
  ///    alone it would be listed as an object.
  ///
  /// Every commit writes a sidecar, since it holds the rev the etag is read
  /// from.
  ///
  /// A failure before the body rename removes the temps this call made, which
  /// never include a moved body's source, and leaves [path] as it was: its
  /// metadata is still answered, from the previous entry of a sidecar that
  /// was committed or from the old sidecar. A flush that fails is never
  /// retried: the write has failed, and the kernel may have dropped the data
  /// it could not write.
  ///
  /// [holdWhileFilling] holds [path] from the first step: for a body whose
  /// bytes are already in memory, so that its fill is as short as its commit,
  /// and a prefix delete asked for meanwhile cannot remove the folder or the
  /// temp it fills.
  ///
  /// The commit reports the change of stored bytes at [path] right after the
  /// body rename, unless [reportChanges] is false: a path of another host's
  /// is not a key of this backend.
  Future<void> replace(
    String path,
    FilledBody body, {
    required String? contentType,
    required Map<String, String> metadata,
    DateTime? agedFrom,
    bool holdWhileFilling = false,
    bool reportChanges = true,
    bool ifAbsent = false,
    String? ifMatch,
  }) {
    Future<void> replace({required bool held}) => _fillAndCommit(
      path,
      body,
      contentType: contentType,
      metadata: metadata,
      agedFrom: agedFrom,
      held: held,
      reportChanges: reportChanges,
      ifAbsent: ifAbsent,
      ifMatch: ifMatch,
    );
    if (holdWhileFilling) {
      return _gate.queue.run(path, () => replace(held: true));
    }
    // A fill that holds no key still starts after what holds the key now: a
    // prefix delete that is running removes the folder and the temp a fill
    // would create inside the tree it is deleting.
    return _gate.queue.run(path, () async {}).then((_) => replace(held: false));
  }

  Future<void> _fillAndCommit(
    String path,
    FilledBody body, {
    required String? contentType,
    required Map<String, String> metadata,
    DateTime? agedFrom,
    required bool held,
    required bool reportChanges,
    required bool ifAbsent,
    required String? ifMatch,
  }) async {
    // One fill permission for the whole fill: the mark, the folder and the
    // body's temp use it, so a fill asks the clock once before its first temp.
    final fill = await _gate.mayFill();
    for (var round = 1; ; round++) {
      try {
        return await _fillOnce(
          fill,
          path,
          body,
          contentType: contentType,
          metadata: metadata,
          agedFrom: agedFrom,
          held: held,
          reportChanges: reportChanges,
          ifAbsent: ifAbsent,
          ifMatch: ifMatch,
        );
      } on FolderTaken catch (taken) {
        if (round == NameConflicts.rounds || body.begun) {
          Error.throwWithStackTrace(taken.error, taken.stack);
        }
      }
    }
  }

  /// One round of [_fillAndCommit], which throws [FolderTaken] when the folder
  /// it made for the temp was gone before the temp was in it.
  Future<void> _fillOnce(
    MayChange fill,
    String path,
    FilledBody body, {
    required String? contentType,
    required Map<String, String> metadata,
    required DateTime? agedFrom,
    required bool held,
    required bool reportChanges,
    required bool ifAbsent,
    required String? ifMatch,
  }) async {
    // The format mark is durable before the object's first byte: a store that
    // holds an object always holds its mark, and no mark means format 1.
    await _opening.ensureFormatMark(held: fill);
    if (await folders.create(path, held: fill)) {
      _opening.forget();
      await _owners.forget();
      await _opening.ensureFormatMark(held: fill);
    }
    final temps = <String>[];
    await _owners.take();
    // A write that dispose stopped waiting for makes no temp.
    _context.checkNotStopped();
    final bodyPath = _owners.tempBeside(path);
    final int? crc;
    // The fill is the long part, and holds no key: another write of the key
    // may commit while this one fills.
    try {
      temps.add(bodyPath);
      // The checksum is for a later check of the bytes alone: no read chooses
      // between two bodies by it. An object without metadata in a bucket that
      // keeps no checksum is not walked for one.
      final wantCrc =
          _context.checksum || contentType != null || metadata.isNotEmpty;
      crc = await body.fill(fill, bodyPath, wantCrc: wantCrc);
    } catch (error, stack) {
      await _pairs.removeTemps(await _gate.mayCleanUp(), temps);
      if (error is FileSystemException) {
        await _conflicts.refuseTaken(path, error, stack);
      }
      Error.throwWithStackTrace(error, stack);
    }
    Future<void> commit() => _commitObject(
      path,
      bodyPath: bodyPath,
      crc: crc,
      temps: temps,
      contentType: contentType,
      metadata: metadata,
      agedFrom: agedFrom,
      reportChanges: reportChanges,
      ifAbsent: ifAbsent,
      ifMatch: ifMatch,
    );
    await (held ? commit() : _gate.queue.run(path, commit));
  }

  /// Steps 2 to 5 of [replace] for a filled body: the commit of the temp
  /// at [bodyPath] to [path], under the lock file of the key's stripe, which
  /// is held for all of it, so no other instance on the machine commits to the
  /// key meanwhile. A lock that cannot be taken removes the temps and fails
  /// the commit. The caller holds the queue for [path].
  ///
  /// A commit that meets work in progress of another key ([UnfinishedInTheWay])
  /// lets its lock go and is made once more under the lock files of all keys.
  Future<void> _commitObject(
    String path, {
    required String bodyPath,
    required int? crc,
    required List<String> temps,
    required String? contentType,
    required Map<String, String> metadata,
    DateTime? agedFrom,
    required bool reportChanges,
    required bool ifAbsent,
    required String? ifMatch,
  }) async {
    var locked = false;
    Future<void> commitUnder(Set<int> stripes) {
      locked = false;
      return _gate.changing(stripes, (change) async {
        locked = true;
        await commitLocked(
          change,
          path,
          bodyPath: bodyPath,
          movedFacts: null,
          crc: crc,
          moved: false,
          temps: temps,
          contentType: contentType,
          metadata: metadata,
          reportChanges: reportChanges,
          ifAbsent: ifAbsent,
          ifMatch: ifMatch,
          agedFrom: agedFrom,
        );
      });
    }

    try {
      try {
        await commitUnder({_gate.stripeOf(_paths.keyOfPath(path))});
      } on UnfinishedInTheWay {
        await commitUnder(CommitGate.keyStripes);
      }
    } catch (error, stack) {
      if (!locked) {
        await _pairs.removeTemps(await _gate.mayCleanUp(), temps);
      }
      Error.throwWithStackTrace(error, stack);
    }
  }

  /// The commit of [_commitObject] and `ObjectTransfers.move`, run by a caller
  /// that [change] proves to hold the stripe locks of [path] and, for a moved
  /// body, of its source. A condition
  /// that does not hold throws [PreconditionFailedError] before anything is
  /// changed, and the temps are removed.
  ///
  /// The body at [bodyPath] is a temp that is whole, or, when [moved], the
  /// file of another object with [movedFacts]. A filled body has the time its
  /// temp was written, which the sidecar names; no time comes from the bucket's
  /// clock, which counts the commit. A filled body gets another time only when it
  /// ties the body it replaces, and a
  /// moved body keeps its own time unless that ties the body it replaces. A
  /// moved body has a path of its own: with [bodyPath] and [path] one, the last
  /// step would remove the object it had just committed, so that is refused.
  ///
  /// [movedSidecar] is the content of a moved object's metadata file.
  ///
  /// Two signals ask the caller to call again, with nothing changed at [path]:
  /// [UnfinishedInTheWay], under the lock files of all keys and never when
  /// [change] holds them, with the temps kept; and, for a moved body alone,
  /// [FolderTaken], after the folder is made again.
  Future<void> commitLocked(
    MayChange change,
    String path, {
    required String bodyPath,
    required FileFacts? movedFacts,
    required int? crc,
    required bool moved,
    required List<String> temps,
    required String? contentType,
    required Map<String, String> metadata,
    required bool reportChanges,
    bool ifAbsent = false,
    String? ifMatch,
    DateTime? agedFrom,
    Uint8List? movedSidecar,
    Carried incomingCarried = Carried.none,
    BodyIdentity? movedBody,
  }) async {
    if (bodyPath == path) {
      throw ArgumentError.value(path, 'bodyPath', 'is the path it commits to');
    }
    final folder = parentOf(path);
    final sidecarPath = _paths.sidecarOf(path);
    var committedSidecar = false;
    var committed = false;
    var sourceHoldsAnother = false;
    // The notices of the keys this commit changes, closed on every path out
    // with what is true by then. The source of a move is unknown from the
    // rename until its name is seen to be gone.
    String? destKey;
    var destBefore = 0;
    var destAfter = 0;
    String? sourceKey;
    final sourceSize = movedFacts?.size ?? 0;
    var sourceAfter = sourceSize;
    var sourceUnknown = false;
    late final FileFacts bodyFacts;
    try {
      // The condition is checked before the clock is touched, under the
      // locks: a change that does not hold takes no time and counts no commit.
      await _pairs.checkCondition(path, ifAbsent: ifAbsent, ifMatch: ifMatch);
      // What the key holds now, read before the clock is taken: the replaced
      // file's stat and, when a sidecar exists, the entry it gives.
      final hadSidecar = await _context.os.fileExists(sidecarPath);
      final oldFacts = await _context.os.statFile(path);
      if (oldFacts == null && hadSidecar) await _conflicts.refuseOlder(path);
      final old = oldFacts != null && hadSidecar
          ? await _pairs.replacedEntry(path, oldFacts)
          : SidecarEntry.none;
      // The new object carries only the unknown fields its caller brings: a
      // replace brings none, and a move brings the source's. The replaced
      // object's own fields go with it into `previous`.
      await _clock.count(
        change,
        counts: !keys.isStateKey(_paths.keyOfPath(path)),
      );
      final rev = newRev();
      if (movedFacts != null) {
        bodyFacts = await _times.offTie(change, bodyPath, movedFacts, oldFacts);
      } else {
        final facts = await _context.os.statFile(bodyPath);
        if (facts == null) {
          throw FileSystemException('Write temp is gone', bodyPath);
        }
        bodyFacts = await _times.offTie(change, bodyPath, facts, oldFacts);
      }
      // The rename of a moved body removes the source name, so the
      // destination's chain is on the disk before it: a crash must not lose the
      // only folder the body is in.
      if (moved) await _flusher.chain(folder);

      if (reportChanges) {
        destKey = _paths.keyOfPath(path);
        destBefore = oldFacts?.size ?? 0;
        destAfter = destBefore;
        _context.reports.changing(destKey, before: destBefore);
      }
      if (moved) {
        sourceKey = _paths.keyOfPath(bodyPath);
        _context.reports.changing(sourceKey, before: sourceSize);
      }
      // Every commit writes the sidecar, which holds the rev the etag reads.
      final sidecar = Sidecar(
        current: SidecarEntry(
          contentType: contentType,
          metadata: metadata,
          body: _pairs.identityOf(bodyFacts, crc32: crc, was: movedBody),
          rev: rev,
          agedFrom: agedFrom?.toUtc(),
          carried: incomingCarried,
        ),
        previous: SidecarEntry(
          contentType: old.contentType,
          metadata: old.metadata,
          body: oldFacts == null
              ? null
              : _pairs.identityOf(
                  oldFacts,
                  crc32: _pairs.crcIfSame(old, oldFacts),
                  was: old.body,
                ),
          rev: old.rev,
          agedFrom: old.agedFrom,
          carried: old.carried,
        ),
      );
      final key = _paths.keyOfPath(path);
      // The metadata file's name can be a folder of an earlier build's objects.
      await _conflicts.clearing(
        change,
        sidecarPath,
        folderKey: '$key${keys.sidecarSuffix}',
        key: key,
        () async {
          final before = temps.length;
          try {
            await _pairs.commitSidecar(
              change,
              sidecarPath,
              sidecar,
              temps,
              bodyTemp: moved ? null : bodyPath,
              folders: [folder],
            );
          } on FileSystemException catch (error, stack) {
            // The next try fills a temp of its own.
            await _pairs.removeTemps(change, temps.sublist(before));
            temps.length = before;
            Error.throwWithStackTrace(error, stack);
          }
        },
      );
      committedSidecar = !hadSidecar;

      try {
        await _conflicts.clearing(
          change,
          path,
          folderKey: key,
          key: key,
          () => change.os.renameOver(bodyPath, path),
        );
      } catch (error, stack) {
        // The body is not in place, so the sidecar this commit wrote for a key
        // whose path is a folder is removed. A failure to remove it is not the
        // one to report: a metadata file with no object is ignored, and
        // replaced by the next write of the key.
        if (committedSidecar && await _context.os.folderExists(path)) {
          try {
            await change.os.deleteFile(sidecarPath);
          } on FileSystemException {
            // The sweep removes it.
          }
        }
        Error.throwWithStackTrace(error, stack);
      }
      // The commit point has passed: the destination holds the body, and the
      // source name is gone or not, which is found out below.
      committed = true;
      destAfter = bodyFacts.size;
      sourceUnknown = moved;
      // A rename between two names of one file does nothing, and a crash can
      // leave a body under both names: the source name that is still there
      // then names the moved file, and is removed. A file there that is not
      // the moved one is another writer's object, and is left alone with its
      // metadata file.
      if (moved && await _context.os.fileExists(bodyPath)) {
        if (await _namesOneFile(bodyPath, path)) {
          await change.os.deleteFile(bodyPath);
          sourceAfter = 0;
          sourceUnknown = false;
        } else {
          sourceHoldsAnother = true;
        }
      } else if (moved) {
        sourceAfter = 0;
        sourceUnknown = false;
      }
      // The source's folder alone may be gone: a prefix delete of another
      // instance, or a write of a key that is this folder's path, removes an
      // empty one. A folder of the chain that is gone fails the commit.
      if (moved) {
        await _flusher.chainAndLeft(folder, parentOf(bodyPath));
      } else {
        await _flusher.chain(folder);
      }
    } on UnfinishedInTheWay catch (signal, stack) {
      await _times.restoreMoved(change, bodyPath, movedFacts);
      Error.throwWithStackTrace(signal, stack);
    } catch (error, stack) {
      await _pairs.removeTemps(change, temps);
      await _times.restoreMoved(change, bodyPath, movedFacts);
      if (!committed && error is FileSystemException) {
        await _conflicts.refuseTaken(path, error, stack);
      }
      Error.throwWithStackTrace(error, stack);
    } finally {
      if (destKey != null) {
        _context.reports.changed(destKey, before: destBefore, after: destAfter);
      }
      if (sourceKey != null) {
        if (sourceUnknown) {
          _context.reports.unknown(sourceKey);
        } else {
          _context.reports.changed(
            sourceKey,
            before: sourceSize,
            after: sourceAfter,
          );
        }
      }
    }
    if (moved && !sourceHoldsAnother) {
      final sourceSidecar = _paths.sidecarOf(bodyPath);
      if (await _context.os.fileExists(sourceSidecar)) {
        await change.os.deleteFile(sourceSidecar);
        // Cellar's own metadata that a power cut brings back is no object, and
        // the next open removes it. Damaged metadata would be one, and at this
        // level what a call did stays done once it has returned.
        if (_context.durability == Durability.strict &&
            movedSidecar != null &&
            !isCellarOwnedSidecar(movedSidecar)) {
          await _flusher.folders({parentOf(sourceSidecar)});
        }
      }
    }
  }

  /// Whether the two existing paths name one file. A failure to tell (a path
  /// that vanished meanwhile) answers false: nothing is then assumed.
  Future<bool> _namesOneFile(String pathA, String pathB) async {
    try {
      return await _context.os.sameFile(pathA, pathB);
    } on FileSystemException {
      return false;
    }
  }

  /// How many bytes are copied and summed before they are handed to the disk:
  /// a third of a millisecond of work on a desktop machine.
  static const int _sliceLength = 256 * 1024;

  /// The slice of [bytes] that begins at [at], as a copy that is added to
  /// [crc]: the caller may change its own list while the disk writes, and the
  /// sum has to be of what the file holds.
  static Uint8List _sliceOf(List<int> bytes, int at, Crc32 crc) {
    final slice = Uint8List(min(_sliceLength, bytes.length - at))
      ..setRange(0, min(_sliceLength, bytes.length - at), bytes, at);
    crc.add(slice);
    return slice;
  }

  /// Writes [bytes] to [sink] and, unless [crc] is null, adds what it writes to
  /// [crc]. While the disk writes one slice the next is made ready, so at most
  /// two are held.
  Future<void> _addTo(FileWriter sink, List<int> bytes, Crc32? crc) async {
    if (crc == null) return sink.add(bytes);
    Future<void>? before;
    for (var at = 0; at < bytes.length; at += _sliceLength) {
      final slice = _sliceOf(bytes, at, crc);
      if (before != null) await before;
      _context.checkNotStopped();
      before = sink.add(slice);
    }
    if (before != null) await before;
  }

  /// Runs [write] on a sink of the file at [temp] and closes it, also when
  /// [write] fails.
  static Future<void> _throughSink(
    MayChange fill,
    String temp,
    Future<void> Function(FileWriter sink) write,
  ) async {
    final sink = await fill.os.openWrite(temp);
    try {
      await write(sink);
      await sink.close();
    } catch (error, stack) {
      try {
        await sink.close();
      } on FileSystemException {
        // The sink may already be broken; removing the temp is what
        // matters.
      }
      Error.throwWithStackTrace(error, stack);
    }
  }

  /// What `FileSystemBackend.writeStream` does.
  Future<void> writeStream(
    String key,
    Stream<List<int>> byteStream, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    _context.checkNotDisposed();
    checkConditionsExclusive(options);
    refuseEncryptionAsked(key, options, 'FileSystemBackend');
    final file = _paths.newFile(key);

    await _opening.writingFrom(key, byteStream, (source) async {
      // Fails fast when the condition already does not hold, before any
      // byte is read from the stream. It decides nothing: the check at the
      // commit is the one that counts.
      await _gate.readingPair(
        key,
        () => _pairs.checkCondition(
          file,
          ifAbsent: options.ifAbsent,
          ifMatch: options.ifMatch,
        ),
        ifAbsent: () {},
      );
      await _backup.ensure();
      // A stream that errors (or a crash) must never leave a readable
      // partial object at the key — a torn cache fill or interrupted
      // upload would otherwise be served as complete.
      late final FilledBody streamed;
      streamed = FilledBody((fill, temp, {required wantCrc}) async {
        final crc = wantCrc ? Crc32() : null;
        await _throughSink(fill, temp, (sink) async {
          streamed.begun = true;
          var bytesWritten = 0;
          await for (final chunk in source) {
            await _addTo(sink, chunk, crc);
            bytesWritten += chunk.length;
            tell(() => options.onProgress?.call(bytesWritten, null));
          }
        });
        return crc?.value;
      });
      await replace(
        file,
        streamed,
        contentType: options.contentType,
        metadata: options.metadata,
        agedFrom: options.agedFrom,
        ifAbsent: options.ifAbsent,
        ifMatch: options.ifMatch,
      );
    });
  }

  /// What `FileSystemBackend.write` does.
  Future<void> write(
    String key,
    Uint8List bytes, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    _context.checkNotDisposed();
    checkConditionsExclusive(options);
    refuseEncryptionAsked(key, options, 'FileSystemBackend');
    final file = _paths.newFile(key);
    await _opening.writing(key, () async {
      await _gate.readingPair(
        key,
        () => _pairs.checkCondition(
          file,
          ifAbsent: options.ifAbsent,
          ifMatch: options.ifMatch,
        ),
        ifAbsent: () {},
      );
      await _backup.ensure();
      await replace(
        file,
        FilledBody((fill, temp, {required wantCrc}) async {
          if (!wantCrc) {
            await fill.os.writeFile(temp, bytes);
            return null;
          }
          final crc = Crc32();
          if (bytes.length <= _sliceLength) {
            await fill.os.writeFile(temp, _sliceOf(bytes, 0, crc));
          } else {
            await _throughSink(fill, temp, (sink) => _addTo(sink, bytes, crc));
          }
          return crc.value;
        }),
        contentType: options.contentType,
        metadata: options.metadata,
        agedFrom: options.agedFrom,
        holdWhileFilling: true,
        ifAbsent: options.ifAbsent,
        ifMatch: options.ifMatch,
      );
    });
  }
}
