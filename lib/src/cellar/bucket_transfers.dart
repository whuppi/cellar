import 'dart:async';

import 'package:cellar/src/cellar/locked_backend.dart';
import 'package:cellar/src/cellar/cellar_change.dart';
import 'package:cellar/src/cellar/scope_volumes.dart';
import 'package:cellar/src/cellar/storage_scope.dart';
import 'package:cellar/src/contract/capabilities/durable_point.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/object_info.dart';
import 'package:cellar/src/contract/write_options.dart';
import 'package:cellar/src/rules/encryption_asked.dart';
import 'package:cellar/src/rules/object_version.dart';
import 'package:cellar/src/rules/write_conditions.dart';

/// Copies and moves objects within a bucket and between two.
final class BucketTransfers {
  /// Made once by `Cellar`, after the parts it works with.
  BucketTransfers({
    required this._defaultBucket,
    required this._scopeFor,
    required this._announce,
  });
  final String _defaultBucket;
  final StorageScope Function(String? bucket) _scopeFor;
  final void Function(CellarChange change) _announce;

  /// What `Cellar.copy` does.
  Future<void> copy(
    String fromKey,
    String toKey, {
    String? bucket,
    String? toBucket,
    bool ifAbsent = false,
  }) {
    final from = bucket ?? _defaultBucket;
    final to = toBucket ?? from;
    final sameBucket = to == from && !ifAbsent;
    return announcingChange(
      (steps) async {
        if (sameBucket) {
          await _scopeFor(from).copyInSteps(steps, fromKey, toKey);
        } else {
          await _copyAcrossBuckets(
            steps,
            fromBucket: from,
            fromKey: fromKey,
            toBucket: to,
            toKey: toKey,
            ifAbsent: ifAbsent,
          );
        }
      },
      [KeyChanged(to, toKey)],
      _announce,
    );
  }

  /// What `Cellar.move` does.
  Future<void> move(
    String fromKey,
    String toKey, {
    String? bucket,
    String? toBucket,
    bool ifAbsent = false,
  }) {
    final from = bucket ?? _defaultBucket;
    final to = toBucket ?? from;
    // A move onto its own key changes nothing, so it announces nothing.
    final sameKey = to == from && fromKey == toKey;
    return announcingChange(
      (steps) async {
        if (to == from && !ifAbsent) {
          await _scopeFor(from).moveInSteps(steps, fromKey, toKey);
        } else {
          await _moveAcrossBuckets(
            steps,
            fromBucket: from,
            fromKey: fromKey,
            toBucket: to,
            toKey: toKey,
            ifAbsent: ifAbsent,
          );
        }
      },
      sameKey ? const [] : [KeyChanged(from, fromKey), KeyChanged(to, toKey)],
      _announce,
    );
  }

  /// A copy that keeps the age, then the delete of the version it read: each a
  /// step of [steps]. The delete waits until the copy survives any power cut
  /// that the delete survives.
  Future<void> _moveAcrossBuckets(
    ChangeSteps steps, {
    required String fromBucket,
    required String fromKey,
    required String toBucket,
    required String toKey,
    bool ifAbsent = false,
  }) async {
    final read = await _copyAcrossBuckets(
      steps,
      fromBucket: fromBucket,
      fromKey: fromKey,
      toBucket: toBucket,
      toKey: toKey,
      ifAbsent: ifAbsent,
      keepAge: true,
    );
    final src = _scopeFor(fromBucket);
    await durablePointOf(_scopeFor(toBucket).backend)
        ?.reach(source: durablePointOf(src.backend));
    await steps.step(() => src.deleteVersion(fromKey, read));
  }

  /// How many attempts a cross-bucket copy makes when the source changes
  /// between the head that named its version and the end of its body.
  static const int _copyAcrossBucketsAttempts = 3;

  /// The copy itself, without announcing it. Bulk callers announce one
  /// prefix change for the whole run instead of one event per key. Answers
  /// the head of the version it read.
  ///
  /// The body and the metadata come from one version of the source: the body is
  /// checked at its end against the head that names the metadata
  /// ([isSameVersion]). A source that changed meanwhile is read again, in at most
  /// [_copyAcrossBucketsAttempts] attempts, and then the copy fails with
  /// [PreconditionFailedError] naming the key. With [ifAbsent] the
  /// destination is written only when [toKey] holds no object: one that is
  /// there, or that appears before the commit, fails with
  /// [PreconditionFailedError] naming [toKey]. The source's head is read again
  /// after the body's last chunk, before the destination commits, so a source
  /// that changed by then commits nothing. It is read once more after the
  /// commit, and a source that changed by then is copied again. With [keepAge]
  /// the destination keeps the source's age stamp, as a move does.
  ///
  /// An encrypted object stays encrypted: the destination encrypts it under its
  /// own key, or the call fails before the body is read. The destination's
  /// default decides only for a source that is not encrypted.
  Future<ObjectInfo> _copyAcrossBuckets(
    ChangeSteps steps, {
    required String fromBucket,
    required String fromKey,
    required String toBucket,
    required String toKey,
    bool ifAbsent = false,
    bool keepAge = false,
  }) async {
    final src = _scopeFor(fromBucket);
    final dst = _scopeFor(toBucket);
    if (ifAbsent && !dst.backend.capabilities.conditions) {
      throw conditionsMissing(toKey, LockedBackend.nameOf(dst.backend));
    }
    String? expected;
    String? actual;
    String? destEtag;
    for (var attempt = 0; attempt < _copyAcrossBucketsAttempts; attempt++) {
      final head = await src.head(fromKey);
      if (head == null) throw ObjectNotFoundError(fromKey);
      if (head.encrypted && !dst.backend.capabilities.encryption) {
        throw encryptionMissing(
          toKey,
          LockedBackend.nameOf(dst.backend),
          needed:
              'the source object is encrypted, and a copy or a move keeps '
              'it encrypted',
        );
      }
      if (ifAbsent && attempt == 0) {
        final existing = await dst.head(toKey);
        if (existing != null) {
          throw PreconditionFailedError(
            toKey,
            expected: null,
            actual: existing.etag,
          );
        }
      }
      try {
        await steps.step(
          () => dst.writeStream(
            toKey,
            _bodyWhileUnchanged(src, fromKey, head),
            WriteOptions(
              encrypt: head.encrypted ? true : null,
              contentType: head.contentType,
              metadata: head.metadata,
              agedFrom: keepAge ? src.ageToKeep(head) : null,
              ifAbsent: ifAbsent && destEtag == null,
              ifMatch: ifAbsent ? destEtag : null,
            ),
          ),
          unchanged: (error) => error is _SourceMoved,
        );
      } on _SourceMoved {
        expected = head.etag;
        actual = (await src.head(fromKey))?.etag;
        if (ifAbsent) destEtag = (await dst.head(toKey))?.etag;
        continue;
      }
      final after = await src.head(fromKey);
      if (after != null && isSameVersion(head, after)) return head;
      expected = head.etag;
      actual = after?.etag;
      if (ifAbsent) destEtag = (await dst.head(toKey))?.etag;
    }
    throw PreconditionFailedError(fromKey, expected: expected, actual: actual);
  }

  /// The body of [fromKey] as the version [read] describes it. A version that has
  /// moved by the end of the body fails the stream, so the destination's write
  /// commits nothing.
  Stream<List<int>> _bodyWhileUnchanged(
    StorageScope src,
    String fromKey,
    ObjectInfo read,
  ) async* {
    yield* src.readStream(fromKey);
    final now = await src.head(fromKey);
    if (now == null || !isSameVersion(read, now)) throw const _SourceMoved();
  }

  /// What `Cellar.copyPrefix` does.
  Future<void> copyPrefix(
    String fromPrefix,
    String toPrefix, {
    String? bucket,
    String? toBucket,
  }) {
    final from = bucket ?? _defaultBucket;
    final to = toBucket ?? from;
    // A copy onto its own prefix changes nothing, so it announces nothing.
    final samePrefix = to == from && fromPrefix == toPrefix;
    return announcingChange(
      (steps) => _copyPrefix(
        steps,
        fromPrefix,
        toPrefix,
        bucket: bucket,
        toBucket: toBucket,
      ),
      samePrefix ? const [] : [PrefixChanged(to, toPrefix)],
      _announce,
    );
  }

  Future<void> _copyPrefix(
    ChangeSteps steps,
    String fromPrefix,
    String toPrefix, {
    String? bucket,
    String? toBucket,
  }) async {
    final from = bucket ?? _defaultBucket;
    final to = toBucket ?? from;
    final src = _scopeFor(from);
    final dst = _scopeFor(to);
    await _refuseVolumesInto(src, dst, fromPrefix);
    final keys = await src.listKeys(fromPrefix);
    if (to == from) {
      if (fromPrefix == toPrefix) return;
      await _refuseOverlap(src, keys, fromPrefix, toPrefix);
    }
    // Every target is checked before the first object is copied.
    for (final key in keys) {
      await dst.checkCreatable('$toPrefix${key.substring(fromPrefix.length)}');
    }
    await _checkVolumeTargets(src, dst, fromPrefix, toPrefix);
    for (final key in keys) {
      final target = '$toPrefix${key.substring(fromPrefix.length)}';
      if (to == from) {
        await src.copyInSteps(steps, key, target);
      } else {
        await _copyAcrossBuckets(
          steps,
          fromBucket: from,
          fromKey: key,
          toBucket: to,
          toKey: target,
        );
      }
    }
    final refused = <String>[];
    if (src.backend.capabilities.volumes != null) {
      for (final key in await src.volumeKeys(fromPrefix)) {
        try {
          await src.copyVolumeToScope(
            key,
            dst,
            '$toPrefix${key.substring(fromPrefix.length)}',
          );
        } on VolumeInUseError catch (error) {
          refused.addAll(error.keys);
        }
      }
    }
    if (refused.isNotEmpty) throw VolumeInUseError(refused);
  }

  /// What `Cellar.movePrefix` does.
  Future<void> movePrefix(
    String fromPrefix,
    String toPrefix, {
    String? bucket,
    String? toBucket,
  }) {
    final from = bucket ?? _defaultBucket;
    final to = toBucket ?? from;
    // A move onto its own prefix changes nothing, so it announces nothing.
    final samePrefix = to == from && fromPrefix == toPrefix;
    return announcingChange(
      (steps) => _movePrefix(
        steps,
        fromPrefix,
        toPrefix,
        bucket: bucket,
        toBucket: toBucket,
      ),
      samePrefix
          ? const []
          : [PrefixChanged(from, fromPrefix), PrefixChanged(to, toPrefix)],
      _announce,
    );
  }

  Future<void> _movePrefix(
    ChangeSteps steps,
    String fromPrefix,
    String toPrefix, {
    String? bucket,
    String? toBucket,
  }) async {
    final from = bucket ?? _defaultBucket;
    final to = toBucket ?? from;
    final src = _scopeFor(from);
    final dst = _scopeFor(to);
    await _refuseVolumesInto(src, dst, fromPrefix);
    final keys = await src.listKeys(fromPrefix);
    final sameBucket = to == from;
    if (sameBucket) {
      if (fromPrefix == toPrefix) return;
      await _refuseOverlap(src, keys, fromPrefix, toPrefix);
    }
    // Every target is checked before the first object is moved.
    for (final key in keys) {
      await dst.checkCreatable('$toPrefix${key.substring(fromPrefix.length)}');
    }
    await _checkVolumeTargets(src, dst, fromPrefix, toPrefix);
    for (final key in keys) {
      final target = '$toPrefix${key.substring(fromPrefix.length)}';
      if (sameBucket) {
        await src.moveInSteps(steps, key, target);
      } else {
        await _moveAcrossBuckets(
          steps,
          fromBucket: from,
          fromKey: key,
          toBucket: to,
          toKey: target,
        );
      }
    }
    final refused = <String>[];
    if (src.backend.capabilities.volumes != null) {
      for (final key in await src.volumeKeys(fromPrefix)) {
        try {
          await src.moveVolumeToScope(
            key,
            dst,
            '$toPrefix${key.substring(fromPrefix.length)}',
          );
        } on VolumeInUseError catch (error) {
          refused.addAll(error.keys);
        }
      }
    }
    if (refused.isNotEmpty) throw VolumeInUseError(refused);
  }

  /// Objects `moveBucket` reads from the source at once: a page of keys and
  /// sizes, never an object's metadata.
  static const int _moveBucketPageSize = 100;

  /// What `Cellar.moveBucket` does.
  Future<void> moveBucket({
    required String fromBucket,
    required String toBucket,
    bool Function(String key)? filter,
  }) => announcingChange(
    (steps) => _moveBucket(
      steps,
      fromBucket: fromBucket,
      toBucket: toBucket,
      filter: filter,
    ),
    [PrefixChanged(fromBucket, ''), PrefixChanged(toBucket, '')],
    _announce,
  );

  Future<void> _moveBucket(
    ChangeSteps steps, {
    required String fromBucket,
    required String toBucket,
    bool Function(String key)? filter,
  }) async {
    if (fromBucket == toBucket) {
      throw ArgumentError.value(
        toBucket,
        'toBucket',
        'must differ from fromBucket',
      );
    }
    final src = _scopeFor(fromBucket);
    await _refuseVolumesInto(src, _scopeFor(toBucket), '');
    // A page's keys are scope-relative already: the keys the caller wrote.
    // Deleting the keys a page returned never costs the walk an object that
    // stays, since a page promises every object that exists for the whole
    // walk.
    String? cursor;
    do {
      final page = await src.listPage(
        '',
        cursor: cursor,
        limit: _moveBucketPageSize,
      );
      for (final entry in page.entries) {
        final key = entry.key;
        if (filter != null && !filter(key)) continue;
        await _moveAcrossBuckets(
          steps,
          fromBucket: fromBucket,
          fromKey: key,
          toBucket: toBucket,
          toKey: key,
        );
      }
      cursor = page.cursor;
    } while (cursor != null);
    final dst = _scopeFor(toBucket);
    final refused = <String>[];
    if (src.backend.capabilities.volumes != null) {
      for (final key in await src.volumeKeys('')) {
        if (filter != null && !filter(key)) continue;
        try {
          await src.moveVolumeToScope(key, dst, key);
        } on VolumeInUseError catch (error) {
          refused.addAll(error.keys);
        }
      }
    }
    if (refused.isNotEmpty) throw VolumeInUseError(refused);
  }

  /// Refuses a bulk copy or move inside one bucket when a target key is also
  /// one of its source keys: an object would replace one that is still to be
  /// read, in whatever order the walk gives them. [keys] are the objects under
  /// [fromPrefix]; the volumes under it are looked at the same way.
  Future<void> _refuseOverlap(
    StorageScope src,
    List<String> keys,
    String fromPrefix,
    String toPrefix,
  ) async {
    // A target starts with toPrefix and a source with fromPrefix, so none is
    // both unless one prefix begins with the other.
    if (!toPrefix.startsWith(fromPrefix) && !fromPrefix.startsWith(toPrefix)) {
      return;
    }
    final volumes = src.backend.capabilities.volumes == null
        ? const <String>[]
        : await src.volumeKeys(fromPrefix);
    for (final sources in [keys.toSet(), volumes.toSet()]) {
      for (final key in sources) {
        final target = '$toPrefix${key.substring(fromPrefix.length)}';
        if (!sources.contains(target)) continue;
        throw ArgumentError.value(
          toPrefix,
          'toPrefix',
          'overlaps the prefix "$fromPrefix" in the same bucket: "$key" would '
              'go to "$target", which is itself under "$fromPrefix". Nothing '
              'was changed',
        );
      }
    }
  }

  /// Checks the target of every volume under [fromPrefix] before the first
  /// object of the prefix moves: the volumes are copied after the objects, so
  /// a target too long for the key limit must be found first.
  Future<void> _checkVolumeTargets(
    StorageScope src,
    StorageScope dst,
    String fromPrefix,
    String toPrefix,
  ) async {
    if (src.backend.capabilities.volumes == null) return;
    for (final key in await src.volumeKeys(fromPrefix)) {
      await dst.checkCreatable('$toPrefix${key.substring(fromPrefix.length)}');
    }
  }

  /// Refuses a copy or a move that would bring volumes from [src] into [dst]
  /// before any object moves: a bucket under the cache root takes no volume.
  Future<void> _refuseVolumesInto(
    StorageScope src,
    StorageScope dst,
    String prefix,
  ) async {
    if (src.backend.capabilities.volumes == null) return;
    if ((await src.volumeKeys(prefix)).isNotEmpty) dst.refuseVolume();
  }
}

/// Ends the body of a cross-bucket copy whose source moved, so that the copy
/// reads the source again.
final class _SourceMoved implements Exception {
  const _SourceMoved();
}
