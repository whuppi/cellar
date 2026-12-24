import 'dart:async';

import 'package:cellar/src/cellar/cellar_change.dart';
import 'package:cellar/src/cellar/scope_volumes.dart';
import 'package:cellar/src/cellar/storage_scope.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/write_options.dart';
import 'package:cellar/src/rules/write_conditions.dart';

/// Copies and moves objects within a bucket and between two.
final class BucketTransfers {
  /// Made once by the backend, after the parts it works with.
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
  }) async {
    final from = bucket ?? _defaultBucket;
    final to = toBucket ?? from;
    if (to == from && !ifAbsent) {
      await _scopeFor(from).copy(fromKey, toKey);
    } else {
      await _copyAcrossBuckets(
        fromBucket: from,
        fromKey: fromKey,
        toBucket: to,
        toKey: toKey,
        ifAbsent: ifAbsent,
      );
    }
    _announce(KeyChanged(to, toKey));
  }

  /// What `Cellar.move` does.
  Future<void> move(
    String fromKey,
    String toKey, {
    String? bucket,
    String? toBucket,
    bool ifAbsent = false,
  }) async {
    final from = bucket ?? _defaultBucket;
    final to = toBucket ?? from;
    if (to == from) {
      if (!ifAbsent) {
        await _scopeFor(from).move(fromKey, toKey);
        if (fromKey == toKey) return;
      } else {
        final etag = await _copyAcrossBuckets(
          fromBucket: from,
          fromKey: fromKey,
          toBucket: to,
          toKey: toKey,
          ifAbsent: true,
        );
        await _scopeFor(from).delete(fromKey, ifMatch: etag);
      }
    } else {
      final etag = await _copyAcrossBuckets(
        fromBucket: from,
        fromKey: fromKey,
        toBucket: to,
        toKey: toKey,
        ifAbsent: ifAbsent,
      );
      await _scopeFor(from).delete(fromKey, ifMatch: etag);
    }
    _announce(KeyChanged(from, fromKey));
    _announce(KeyChanged(to, toKey));
  }

  /// How many times a cross-bucket copy reads again when the source moves
  /// between the head that named its version and the end of its body.
  static const int _copyAcrossBucketsAttempts = 3;

  /// The copy itself, without announcing it. Bulk callers announce one
  /// prefix change for the whole run instead of one event per key. Answers
  /// the etag of the version it read, or null on a backend that keeps none.
  ///
  /// The body and the metadata come from one version of the source: the head
  /// that names the metadata carries the etag the body is checked against at
  /// its end. A source that changed meanwhile is read again, at most
  /// [_copyAcrossBucketsAttempts] times, and then fails with
  /// [PreconditionFailedError] naming the key. With [ifAbsent] the
  /// destination is written only when [toKey] holds no object: one that is
  /// there, or that appears before the commit, fails with
  /// [PreconditionFailedError] naming [toKey].
  Future<String?> _copyAcrossBuckets({
    required String fromBucket,
    required String fromKey,
    required String toBucket,
    required String toKey,
    bool ifAbsent = false,
  }) async {
    final src = _scopeFor(fromBucket);
    final dst = _scopeFor(toBucket);
    if (ifAbsent && !dst.backend.capabilities.conditions) {
      throw conditionsMissing(toKey, dst.backend.runtimeType.toString());
    }
    String? expected;
    String? actual;
    String? destEtag;
    for (var attempt = 0; attempt < _copyAcrossBucketsAttempts; attempt++) {
      final head = await src.head(fromKey);
      if (head == null) throw ObjectNotFoundError(fromKey);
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
      final etag = head.etag;
      await dst.writeStream(
        toKey,
        src.readStream(fromKey),
        WriteOptions(
          contentType: head.contentType,
          metadata: head.metadata,
          ifAbsent: ifAbsent && attempt == 0,
          ifMatch: ifAbsent && attempt > 0 ? destEtag : null,
        ),
      );
      if (etag == null) return null;
      final after = await src.head(fromKey);
      if (after != null && after.etag == etag) return etag;
      expected = etag;
      actual = after?.etag;
      if (ifAbsent) destEtag = (await dst.head(toKey))?.etag;
    }
    throw PreconditionFailedError(fromKey, expected: expected, actual: actual);
  }

  /// What `Cellar.copyPrefix` does.
  Future<void> copyPrefix(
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
    // Every target is checked before the first object is copied.
    for (final key in keys) {
      await dst.checkCreatable('$toPrefix${key.substring(fromPrefix.length)}');
    }
    await _checkVolumeTargets(src, dst, fromPrefix, toPrefix);
    for (final key in keys) {
      final target = '$toPrefix${key.substring(fromPrefix.length)}';
      if (to == from) {
        await src.copy(key, target);
      } else {
        await _copyAcrossBuckets(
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
    _announce(PrefixChanged(to, toPrefix));
    if (refused.isNotEmpty) throw VolumeInUseError(refused);
  }

  /// What `Cellar.movePrefix` does.
  Future<void> movePrefix(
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
    if (sameBucket && fromPrefix == toPrefix) return;
    // Every target is checked before the first object is moved.
    for (final key in keys) {
      await dst.checkCreatable('$toPrefix${key.substring(fromPrefix.length)}');
    }
    await _checkVolumeTargets(src, dst, fromPrefix, toPrefix);
    final mover = src.backend.capabilities.mover;
    for (final key in keys) {
      final target = '$toPrefix${key.substring(fromPrefix.length)}';
      if (sameBucket) {
        if (mover != null) {
          await src.move(key, target);
          continue;
        }
        final etag = (await src.head(key))?.etag;
        await src.copy(key, target);
        await src.delete(key, ifMatch: etag);
      } else {
        final etag = await _copyAcrossBuckets(
          fromBucket: from,
          fromKey: key,
          toBucket: to,
          toKey: target,
        );
        await src.delete(key, ifMatch: etag);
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
    _announce(PrefixChanged(from, fromPrefix));
    _announce(PrefixChanged(to, toPrefix));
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
        await _copyAcrossBuckets(
          fromBucket: fromBucket,
          fromKey: key,
          toBucket: toBucket,
          toKey: key,
        );
        await src.delete(key);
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
    _announce(PrefixChanged(fromBucket, ''));
    _announce(PrefixChanged(toBucket, ''));
    if (refused.isNotEmpty) throw VolumeInUseError(refused);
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
