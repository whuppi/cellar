import 'dart:async';
import 'dart:io' show FileSystemException;
import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/store/commit_gate.dart';
import 'package:cellar/src/backends/file_system/store/failure_mapping.dart';
import 'package:cellar/src/backends/file_system/store/object_pairs.dart';
import 'package:cellar/src/backends/file_system/store/own_files.dart';
import 'package:cellar/src/backends/file_system/store/store_context.dart';
import 'package:cellar/src/backends/file_system/store/store_opening.dart';
import 'package:cellar/src/backends/file_system/store/store_paths.dart';
import 'package:cellar/src/contract/capabilities/object_verifier.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/object_info.dart';
import 'package:cellar/src/foundation/bytes_in_turns.dart';
import 'package:cellar/src/foundation/crc32.dart';

/// Reads an object: its bytes, its information, its checksum.
final class ObjectReads {
  /// Made once by the backend, after the parts it works with.
  ObjectReads({
    required this._context,
    required this._gate,
    required this._opening,
    required this._ownFiles,
    required this._pairs,
    required this._paths,
    required this._failures,
  });
  final StoreContext _context;
  final CommitGate _gate;
  final StoreOpening _opening;
  final OwnFiles _ownFiles;
  final ObjectPairs _pairs;
  final StorePaths _paths;
  final FailureMapping _failures;

  /// What `FileSystemBackend.readStream` does.
  Stream<List<int>> readStream(String key) {
    return _readStream(key, _opening.forStream(key));
  }

  Stream<List<int>> _readStream(String key, Future<void>? ready) async* {
    _context.checkNotDisposed();
    if (ready != null) await ready;
    final file = _paths.file(key);
    // The body is opened after this look, so it can be gone by then: an open
    // that fails looks again.
    await _opening.reading(key, () async {
      if (OwnFiles.mayBe(key)) await _ownFiles.refuse(key);
      await _requireBody(key, file);
    });
    final kept = _context.verifyReads
        ? await _opening.reading(key, () => _keptCrc(file))
        : null;
    if (kept == null) {
      yield* _failures.stream(
        key,
        _context.os.openRead(file),
        onUnread: () => _requireBody(key, file),
      );
      return;
    }
    // The bytes go to the caller as they are read; the check comes when the
    // stream ends, and the end is then the error.
    final crc = _context.newCrc32();
    await for (final chunk in _failures.stream(
      key,
      _context.os.openRead(file),
      onUnread: () => _requireBody(key, file),
    )) {
      crc.add(chunk);
      yield chunk;
    }
    await _checkRead(key, file, kept, crc.value);
  }

  /// Throws [ObjectNotFoundError] when [key] has no body at [file].
  Future<void> _requireBody(String key, String file) async {
    if (await _context.os.fileExists(file)) return;
    await _gate.checkEpoch();
    throw ObjectNotFoundError(key);
  }

  /// What `FileSystemBackend.read` does.
  Future<Uint8List> read(String key) async {
    _context.checkNotDisposed();
    final path = _paths.file(key);
    final kept = _context.verifyReads
        ? await _opening.reading(key, () => _keptCrc(path))
        : null;
    final crc = _context.newCrc32();
    final bytes = await _opening.reading(key, () async {
      if (OwnFiles.mayBe(key)) await _ownFiles.refuse(key);
      try {
        final bytes = await _context.os.readFile(path);
        if (kept != null) await addInTurns(crc, bytes);
        return bytes;
      } on FileSystemException catch (error, stack) {
        // Subtype varies by substrate (PathNotFoundException on the real
        // filesystem, base FileSystemException on dart:io-compatible
        // fakes) — decide not-found by existence, then rethrow.
        if (!await _context.os.fileExists(path)) {
          await _gate.checkEpoch();
          throw ObjectNotFoundError(key);
        }
        Error.throwWithStackTrace(error, stack);
      }
    });
    if (kept != null) await _checkRead(key, path, kept, crc.value);
    return bytes;
  }

  /// The body at [path] as it is now and the checksum kept with it; null when
  /// there is no body or no checksum for it. Taken before a read, so the read
  /// can tell a body that was replaced meanwhile from a damaged one.
  Future<({FileFacts facts, List<({int size, int crc})> crcs})?> _keptCrc(
    String path,
  ) async {
    final facts = await _context.os.statFile(path);
    if (facts == null) return null;
    final crcs = await _pairs.committedCrcsAt(path, facts);
    return crcs.isEmpty ? null : (facts: facts, crcs: crcs);
  }

  /// Whether the committed [crcs] name a body of [size] whose CRC-32 is
  /// [actual].
  static bool _namedBy(
    List<({int size, int crc})> crcs,
    int size,
    int actual,
  ) => crcs.any((c) => c.size == size && c.crc == actual);

  /// Throws [CorruptedObjectError] when the bytes of a whole read, whose CRC-32
  /// is [actual], are not the body that [kept] names. A body that is gone or
  /// has another identity now was replaced while it was read: the reader got
  /// a whole body, so the read stands.
  Future<void> _checkRead(
    String key,
    String path,
    ({FileFacts facts, List<({int size, int crc})> crcs}) kept,
    int actual,
  ) async {
    if (_namedBy(kept.crcs, kept.facts.size, actual)) return;
    await _opening.reading(key, () async {
      final now = await _context.os.statFile(path);
      if (now == null || !_pairs.sameBody(now, kept.facts)) return;
      await _gate.checkEpoch();
      throw CorruptedObjectError(
        key,
        cause: _mismatch(kept.facts.size, actual, kept.crcs),
      );
    });
  }

  static String _mismatch(
    int size,
    int actual,
    List<({int size, int crc})> crcs,
  ) {
    final sized = crcs.where((c) => c.size == size);
    if (sized.isEmpty) {
      return 'the stored bytes are $size bytes, the size of none of the bodies '
          'whose checksums are kept with the object';
    }
    return 'the stored bytes have CRC-32 ${Crc32.text(actual)}, but the checksum '
        'kept with the object is ${Crc32.text(sized.first.crc)}';
  }

  /// How many times [verify] starts over when the object is replaced while it
  /// is read.
  static const int _verifyAttempts = 4;

  /// What `verify` of the verifier of `FileSystemBackend` does.
  Future<VerifyOutcome> verify(String key) async {
    _context.checkNotDisposed();
    final path = _paths.file(key);
    return _opening.reading(key, () async {
      if (OwnFiles.mayBe(key)) await _ownFiles.refuse(key);
      try {
        return await _gate.readingPair(
          key,
          () => _verifyRounds(key, path),
          ifAbsent: () => throw ObjectNotFoundError(key),
        );
      } on ObjectNotFoundError catch (error, stack) {
        await _gate.checkEpoch();
        Error.throwWithStackTrace(error, stack);
      } on CorruptedObjectError catch (error, stack) {
        await _gate.checkEpoch();
        Error.throwWithStackTrace(error, stack);
      }
    });
  }

  /// The checks of [verify] without the key's stripe lock: a body replaced
  /// during a check starts the check again, a bounded number of times. Past
  /// them it signals [Contended], and [verify] checks under the stripe.
  Future<VerifyOutcome> _verifyRounds(String key, String path) async {
    for (var attempt = 0; attempt < _verifyAttempts; attempt++) {
      final facts = await _context.os.statFile(path);
      if (facts == null) throw ObjectNotFoundError(key);
      final crcs = await _pairs.committedCrcsAt(path, facts);
      if (crcs.isEmpty) {
        // A body replaced since the stat has an entry this stat does not
        // match, which must not read as a missing checksum.
        final now = await _context.os.statFile(path);
        if (now == null) throw ObjectNotFoundError(key);
        if (_pairs.sameBody(now, facts)) return VerifyOutcome.noChecksum;
        continue;
      }
      final int actual;
      try {
        actual = await _pairs.crcOf(path);
      } on FileSystemException catch (error, stack) {
        if (!await _context.os.fileExists(path)) throw ObjectNotFoundError(key);
        Error.throwWithStackTrace(error, stack);
      }
      if (_namedBy(crcs, facts.size, actual)) return VerifyOutcome.verified;
      final now = await _context.os.statFile(path);
      if (now == null) throw ObjectNotFoundError(key);
      if (_pairs.sameBody(now, facts)) {
        throw CorruptedObjectError(
          key,
          cause: _mismatch(facts.size, actual, crcs),
        );
      }
    }
    throw Contended(
      key,
      'the object was replaced during each of $_verifyAttempts checks',
    );
  }

  /// What `FileSystemBackend.readRange` does.
  Future<Uint8List> readRange(
    String key, {
    required int start,
    required int length,
  }) async {
    _context.checkNotDisposed();
    return _opening.reading(key, () async {
      if (OwnFiles.mayBe(key)) await _ownFiles.refuse(key);
      try {
        return await _context.os.readFileRange(
          _paths.file(key),
          start: start,
          length: length,
        );
      } on FileSystemException catch (error, stack) {
        // Same substrate-varying subtype as in read() — decide by existence.
        if (!await _context.os.fileExists(_paths.file(key))) {
          await _gate.checkEpoch();
          throw ObjectNotFoundError(key);
        }
        Error.throwWithStackTrace(error, stack);
      }
    });
  }

  /// What `FileSystemBackend.head` does.
  Future<ObjectInfo?> head(String key) async {
    _context.checkNotDisposed();
    return _opening.reading(key, () async {
      if (OwnFiles.mayBe(key)) await _ownFiles.refuse(key);
      final info = await _gate.readingPair(
        key,
        () => _headRounds(key),
        ifAbsent: () => null,
      );
      // A missing key is answered only under a mark this build may use.
      if (info == null) await _gate.checkEpoch();
      return info;
    });
  }

  /// The information of [key] read in rounds without its stripe lock. The body
  /// is statted again after the sidecar is read: a body replaced in between is
  /// read again from its new stat, a bounded number of rounds, and a body that
  /// is gone answers null. Past the rounds it signals [Contended], and [head]
  /// reads under the stripe.
  Future<ObjectInfo?> _headRounds(String key) async {
    final path = _paths.file(key);
    final stat = await _context.os.statFile(path);
    if (stat == null) return null;
    var facts = stat;
    for (var round = 1; ; round++) {
      final info = await _pairs.infoOf(key, path, facts);
      final again = await _context.os.statFile(path);
      if (again == null) return null;
      if (_pairs.sameBody(facts, again)) return info;
      if (round == ObjectPairs.weakRounds) {
        throw Contended(
          key,
          'the body changed in each of ${ObjectPairs.weakRounds} reads of its facts',
        );
      }
      facts = again;
    }
  }

  /// What `FileSystemBackend.exists` does.
  Future<bool> exists(String key) async {
    _context.checkNotDisposed();
    return _opening.reading(key, () async {
      if (OwnFiles.mayBe(key)) await _ownFiles.refuse(key);
      final present = await _context.os.fileExists(_paths.file(key));
      if (!present) await _gate.checkEpoch();
      return present;
    });
  }
}
