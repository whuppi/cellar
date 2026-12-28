import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/src/decorators/encrypted/sealed/overwrite.dart';
import 'package:cellar/src/decorators/encrypted/sealed/seal_constants.dart';
import 'package:cellar/src/decorators/encrypted/sealed/seal_frame.dart';
import 'package:cellar/src/decorators/encrypted/sealed/seal_grant.dart';
import 'package:cellar/src/decorators/encrypted/sealed/seal_keys.dart';
import 'package:cellar/src/decorators/encrypted/sealed/seal_problem.dart';
import 'package:cellar/src/decorators/encrypted/sealed/seal_stream.dart';
import 'package:cellar/src/encryption/seal_cipher.dart';
import 'package:cellar/src/foundation/bytes_in_turns.dart';
import 'package:cellar/src/foundation/event_loop/loop_share.dart';

/// Stored bytes of one version of one object.
typedef StoredBytes = Future<Uint8List> Function(int offset, int length);

/// One version of a sealed object whose wrapped data key has opened: its chunk
/// keys, and where its chunks lie.
final class OpenSeal {
  /// The seal of the object at [key], with a chunk key for each run.
  OpenSeal({
    required this.key,
    required this.entry,
    required this.frame,
    required this.etag,
    required this._cipher,
    required this._chunkKeys,
    required this._stored,
  });

  /// The storage key the wrapped data key was opened for.
  final String key;

  /// The seal entry of this version.
  final SealEntry entry;

  /// Where the chunks lie. Its lengths are the store's claim until
  /// [lengthProven].
  final SealFrame frame;

  /// The etag of the record the entry was read from, or null.
  final String? etag;

  final SealCipher _cipher;
  final List<CipherKey> _chunkKeys;
  final StoredBytes _stored;

  bool _lengthProven = false;

  /// Whether the last chunk and the end mark have both opened.
  bool get lengthProven => _lengthProven;

  /// The header's commitment, which matched the data key.
  Uint8List get commitment => entry.header.commitment;

  /// The value that names this content and its runs.
  Uint8List get sealId => sealIdOf(commitment, entry.runsBytes);

  /// The key of chunk [index].
  CipherKey keyOf(int index) => _chunkKeys[entry.runOf(index)];

  /// The key of the end mark.
  CipherKey get lastKey => _chunkKeys.last;

  /// The plaintext of [body], the whole stored body of this version.
  Stream<Uint8List> openWhole(Stream<List<int>> body) => openBody(
    body,
    cipher: _cipher,
    keyOf: keyOf,
    lastKey: lastKey,
    frame: frame,
  );

  /// The plaintext from [start], at most [length] bytes and never past the end.
  ///
  /// It reads the chunks that cover the range, at most [_mostAtOnce] stored
  /// bytes in one read, and the answer grows as they open: the length is the
  /// store's claim, and a false one ends the read at the first chunk that is not
  /// there. A range that touches the last chunk or reaches the end proves the
  /// length too, unless that is done. Throws what the codec throws; a store that
  /// answers fewer bytes than asked is a [SealEndFailure].
  Future<Uint8List> readRange({required int start, required int length}) async {
    if (length <= 0) return Uint8List(0);
    final total = frame.plaintextLength;
    final reachesEnd = length >= total - start;
    final end = reachesEnd ? total : start + length;
    if (start >= total) {
      await proveLength();
      return Uint8List(0);
    }
    final first = frame.chunkOf(start);
    final last = frame.chunkOf(end - 1);
    final proves = !_lengthProven && last == frame.chunkCount - 1;
    final step = max(1, _mostAtOnce ~/ (frame.chunkSize + sealTagLength));
    final parts = <Uint8List>[];
    try {
      for (var at = first; at <= last; at += step) {
        final to = min(at + step - 1, last);
        final chunks = await _open(at, to, withEnd: proves && to == last);
        try {
          final wanted = await joinInTurns([
            for (final (i, chunk) in chunks.indexed)
              Uint8List.sublistView(
                chunk,
                max(0, start - (at + i) * frame.chunkSize),
                min(end - (at + i) * frame.chunkSize, chunk.length),
              ),
          ]);
          // A join of one chunk is a view of it, which is overwritten below.
          parts.add(
            chunks.length == 1
                ? await copyInTurns(wanted, 0, wanted.length, null)
                : wanted,
          );
        } finally {
          await overwriteInTurns(chunks);
        }
      }
      if (parts.length == 1) return parts.removeLast();
      return await joinInTurns(parts);
    } finally {
      await overwriteInTurns(parts);
    }
  }

  /// The most stored bytes that one read of a range asks for, unless a single
  /// chunk is longer: the size of the largest chunk there is.
  static const int _mostAtOnce = 16777216;

  /// Opens the last chunk and the end mark, unless that is done.
  Future<void> proveLength() async {
    if (_lengthProven) return;
    final last = frame.chunkCount - 1;
    for (final chunk in await _open(last < 0 ? 0 : last, last, withEnd: true)) {
      overwrite(chunk);
    }
  }

  /// The plaintext of the chunks [first] to [last], and [withEnd] the end mark
  /// checked, all from one read.
  Future<List<Uint8List>> _open(
    int first,
    int last, {
    required bool withEnd,
  }) async {
    final offset = first <= last
        ? frame.chunkSpan(first).offset
        : frame.endMarkOffset;
    final int end;
    if (withEnd) {
      end = frame.storedLength;
    } else {
      final span = frame.chunkSpan(last);
      end = span.offset + span.length;
    }
    final bytes = await _stored(offset, end - offset);
    if (bytes.length != end - offset) throw const SealEndFailure();
    final chunks = <Uint8List>[];
    for (var i = first; i <= last; i++) {
      final span = frame.chunkSpan(i);
      chunks.add(
        await openChunk(
          cipher: _cipher,
          chunkKey: keyOf(i),
          index: i,
          sealed: Uint8List.sublistView(
            bytes,
            span.offset - offset,
            span.offset - offset + span.length,
          ),
        ),
      );
      if (LoopShare.due() case final turn?) await turn;
    }
    if (withEnd) {
      await openEndMark(
        cipher: _cipher,
        chunkKey: lastKey,
        chunkCount: frame.chunkCount,
        sealed: Uint8List.sublistView(bytes, bytes.length - sealTagLength),
      );
      _lengthProven = true;
    }
    return chunks;
  }

  /// Disposes the chunk keys.
  void dispose() {
    for (final key in _chunkKeys) {
      key.dispose();
    }
  }
}

/// What names one opened version: the storage key, the etag, the stored length
/// and the text of the seal entry; and the id of the wrapping key that this
/// entry names.
typedef SealSessionId = ({
  String key,
  String etag,
  int length,
  String entry,
  String wrappingKeyId,
});

final class _Session {
  _Session(this.seal);

  final Future<OpenSeal> seal;
  int users = 0;
  bool retired = false;
}

/// The seals opened last, so a run of range reads opens a wrapped data key
/// once.
///
/// It holds chunk keys only. No data key and no wrapping key outlives the call
/// that needed it: what has to seal a data key again opens the old wrapped one
/// again. The caller asks the application for the wrapping key before each use,
/// and calls [dropOpenedBy] when there is none.
final class SealSessions {
  /// The most seals kept.
  static const int most = 32;

  /// In order of use, the least recent first.
  final Map<SealSessionId, _Session> _sessions = {};

  /// Whether [close] has run: a seal goes with its last use from then on.
  bool _closed = false;

  /// What [body] answers for the seal of [id], opened by [open] unless it is
  /// kept or being opened. The seal is not disposed while [body] runs.
  Future<T> use<T>(
    SealSessionId id,
    Future<OpenSeal> Function() open,
    Future<T> Function(OpenSeal seal) body,
  ) async {
    final session = _sessions.remove(id) ?? _Session(open());
    _sessions[id] = session;
    session.users++;
    while (_sessions.length > (_closed ? 0 : most)) {
      _retire(_sessions.keys.first);
    }
    try {
      final OpenSeal seal;
      try {
        seal = await session.seal;
      } catch (error, stack) {
        if (identical(_sessions[id], session)) _sessions.remove(id);
        Error.throwWithStackTrace(error, stack);
      }
      return await body(seal);
    } finally {
      session.users--;
      _disposeIfDone(session);
    }
  }

  /// Forgets every seal whose data key the wrapping key [wrappingKeyId] opened;
  /// the chunk keys of one are disposed once no call uses them.
  void dropOpenedBy(String wrappingKeyId) => [
    for (final id in _sessions.keys)
      if (id.wrappingKeyId == wrappingKeyId) id,
  ].forEach(_retire);

  /// Forgets every seal and keeps none from now on: a read that is under way
  /// ends with its seal, and the keys go then.
  void close() {
    _closed = true;
    _sessions.keys.toList().forEach(_retire);
  }

  void _retire(SealSessionId id) {
    final session = _sessions.remove(id)!..retired = true;
    _disposeIfDone(session);
  }

  void _disposeIfDone(_Session session) {
    if (!session.retired || session.users > 0) return;
    session.seal.then((seal) => seal.dispose()).ignore();
  }
}
