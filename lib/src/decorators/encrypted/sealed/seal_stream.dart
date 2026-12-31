/// Seals a stream of plaintext into a body, and opens a body into plaintext.
library;

import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/src/encryption/seal_cipher.dart';
import 'package:cellar/src/foundation/chunk_buffer/chunk_buffer.dart';
import 'package:cellar/src/foundation/event_loop/loop_share.dart';

import 'overwrite.dart';
import 'seal_constants.dart';
import 'seal_frame.dart';
import 'seal_nonce.dart';
import 'seal_problem.dart';
import 'cipher_answer.dart';

final Uint8List _nothing = Uint8List(0);

/// The chunks, then the end mark, one event for each. Run 0 only.
///
/// A chunk is emitted as soon as its bytes are in hand. The stream is listened
/// to once and reads [plaintext] once. It fails with a [StateError] above 2^48
/// bytes.
Stream<Uint8List> sealStream(
  Stream<List<int>> plaintext, {
  required SealCipher cipher,
  required CipherKey chunkKey,
  required int chunkExponent,
}) {
  // The empty body's length checks the exponent; the chunk of exponent e has
  // the size of the frame of any length.
  final chunkSize = sealFrame(
    storedLength: sealLeastBody,
    chunkExponent: chunkExponent,
  )!.chunkSize;
  Uint8List? buffer;
  var filled = 0;
  var total = 0;
  var count = 0;

  Future<Uint8List> seal(Uint8List bytes, {required bool last}) async {
    final nonce = sealNonce(cipher.nonceLength, count, last: last);
    final answer = cipher.seal(chunkKey, nonce, bytes, _nothing);
    return checkCipherAnswer(
      cipher,
      answer is Future<Uint8List> ? await answer : answer,
      bytes.length + sealTagLength,
    );
  }

  return _Pipe(
    plaintext,
    onBytes: (bytes, emit) async {
      if (bytes.length > sealMaxPlaintext - total) {
        throw StateError('plaintext above the seal format limit');
      }
      total += bytes.length;
      var taken = 0;
      while (taken < bytes.length) {
        final chunk = buffer ??= newChunkBuffer(chunkSize);
        final take = min(chunkSize - filled, bytes.length - taken);
        fillChunkBuffer(chunk, filled, bytes, taken, take);
        filled += take;
        taken += take;
        if (filled < chunkSize) continue;
        final sealed = await seal(chunk, last: false);
        count++;
        filled = 0;
        await emit(sealed);
      }
    },
    onEnd: (emit) async {
      if (filled > 0) {
        final rest = Uint8List.sublistView(buffer!, 0, filled);
        final sealed = await seal(rest, last: false);
        count++;
        await emit(sealed);
      }
      await emit(await seal(_nothing, last: true));
    },
    release: () {
      if (buffer case final held?) overwrite(held);
    },
  ).stream;
}

/// The plaintext of the chunk [sealed] at [index]. Throws [SealChunkFailure]
/// when it does not open there; any other failure of the cipher is passed on.
Future<Uint8List> openChunk({
  required SealCipher cipher,
  required CipherKey chunkKey,
  required int index,
  required Uint8List sealed,
}) async {
  final nonce = sealNonce(cipher.nonceLength, index, last: false);
  try {
    final answer = cipher.open(chunkKey, nonce, sealed, _nothing);
    return checkCipherAnswer(
      cipher,
      answer is Future<Uint8List> ? await answer : answer,
      sealed.length - sealTagLength,
    );
  } on SealAuthenticationError {
    throw SealChunkFailure(index);
  }
}

/// Checks that [sealed] is the end mark after [chunkCount] chunks. Throws
/// [SealEndFailure] when it is not; any other failure of the cipher is passed
/// on.
Future<void> openEndMark({
  required SealCipher cipher,
  required CipherKey chunkKey,
  required int chunkCount,
  required Uint8List sealed,
}) async {
  final nonce = sealNonce(cipher.nonceLength, chunkCount, last: true);
  try {
    final answer = cipher.open(chunkKey, nonce, sealed, _nothing);
    checkCipherAnswer(
      cipher,
      answer is Future<Uint8List> ? await answer : answer,
      0,
    );
  } on SealAuthenticationError {
    throw const SealEndFailure();
  }
}

/// The plaintext of a whole body.
///
/// A chunk's plaintext is released only after that chunk opened, and the
/// stream ends cleanly only after the end mark opened and [body] gave exactly
/// the bytes of [frame]. Else it ends with [SealChunkFailure] or
/// [SealEndFailure].
Stream<Uint8List> openBody(
  Stream<List<int>> body, {
  required SealCipher cipher,
  required CipherKey Function(int chunkIndex) keyOf,
  required CipherKey lastKey,
  required SealFrame frame,
}) {
  final count = frame.chunkCount;
  int lengthOf(int index) =>
      index < count ? frame.chunkSpan(index).length : sealTagLength;
  var index = 0;
  var part = newChunkBuffer(lengthOf(0));
  var filled = 0;

  return _Pipe(
    body,
    onBytes: (bytes, emit) async {
      var taken = 0;
      while (taken < bytes.length) {
        // The end mark has opened, and the body goes on.
        if (index > count) throw const SealEndFailure();
        final take = min(part.length - filled, bytes.length - taken);
        fillChunkBuffer(part, filled, bytes, taken, take);
        filled += take;
        taken += take;
        if (filled < part.length) continue;
        if (index == count) {
          await openEndMark(
            cipher: cipher,
            chunkKey: lastKey,
            chunkCount: count,
            sealed: part,
          );
          index++;
          continue;
        }
        final plaintext = await openChunk(
          cipher: cipher,
          chunkKey: keyOf(index),
          index: index,
          sealed: part,
        );
        index++;
        filled = 0;
        final next = lengthOf(index);
        if (next != part.length) part = newChunkBuffer(next);
        await emit(plaintext);
      }
    },
    onEnd: (_) async {
      if (index <= count) throw const SealEndFailure();
    },
    release: () {},
  ).stream;
}

typedef _Emit = Future<void> Function(Uint8List bytes);

/// Ends the work of a pipe whose listener is gone.
final class _Stopped implements Exception {
  const _Stopped();
}

/// A stream made from another by asynchronous work on each event, one event at
/// a time. The source is paused while the work runs and while the listener is
/// paused, and is cancelled at once with the listener, also when it is silent.
final class _Pipe {
  _Pipe(
    this._source, {
    required this._onBytes,
    required this._onEnd,
    required this._release,
  });

  final Stream<List<int>> _source;
  final Future<void> Function(List<int> bytes, _Emit emit) _onBytes;
  final Future<void> Function(_Emit emit) _onEnd;

  /// Overwrites what the work holds, once no call uses it any more.
  final void Function() _release;

  // Synchronous, so a listener that pauses in its handler is seen before the
  // next chunk is made.
  late final StreamController<Uint8List> _out = StreamController(
    sync: true,
    onListen: _listen,
    onPause: () => _input.pause(),
    onResume: _resume,
    onCancel: _cancel,
  );
  late final StreamSubscription<List<int>> _input;
  Future<void> _work = Future.value();
  Completer<void>? _resumed;
  bool _over = false;

  Stream<Uint8List> get stream => _out.stream;

  void _listen() {
    _input = _source.listen(
      (bytes) {
        _input.pause();
        _work = _run(() => _onBytes(bytes, _emit), _input.resume);
      },
      onError: _finish,
      onDone: () => _work = _run(() => _onEnd(_emit), _finish),
    );
  }

  void _resume() {
    _resumed?.complete();
    _resumed = null;
    _input.resume();
  }

  Future<void> _run(Future<void> Function() work, void Function() then) async {
    try {
      await work();
    } on _Stopped {
      return;
    } catch (error, trace) {
      _finish(error, trace);
      return;
    }
    if (!_over) then();
  }

  Future<void> _emit(Uint8List bytes) async {
    if (_over) throw const _Stopped();
    _out.add(bytes);
    // A cipher may answer at once and the listener may be done at once, and
    // then nothing else in this loop lets the event loop go on.
    if (!_over) {
      if (LoopShare.due() case final turn?) await turn;
    }
    if (_out.isPaused && !_over) {
      await (_resumed ??= Completer<void>()).future;
    }
    if (_over) throw const _Stopped();
  }

  void _finish([Object? error, StackTrace? trace]) {
    if (_over) return;
    _over = true;
    _release();
    if (error != null) {
      _input.cancel().ignore();
      _out.addError(error, trace);
    }
    _out.close().ignore();
  }

  Future<void> _cancel() async {
    if (_over) return;
    _over = true;
    _resumed?.complete();
    _resumed = null;
    try {
      await _input.cancel();
    } finally {
      await _work;
      _release();
    }
  }
}
