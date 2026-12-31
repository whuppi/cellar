/// The pieces that let a long loop pause: the share of the event loop, work on
/// large bytes in slices, and the sort in runs. Platform-blind.
library;

import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/src/decorators/encrypted/sealed/overwrite.dart';
import 'package:cellar/src/decorators/encrypted/sealed/seal_stream.dart';
import 'package:cellar/src/decorators/encrypted/store/stream_cipher.dart';
import 'package:cellar/src/foundation/bytes_in_turns.dart';
import 'package:cellar/src/foundation/chunk_buffer/chunk_buffer.dart';
import 'package:cellar/src/foundation/crc32.dart';
import 'package:cellar/src/foundation/event_loop/event_loop.dart';
import 'package:cellar/src/foundation/event_loop/loop_share.dart';
import 'package:cellar/src/foundation/growing_bytes.dart';
import 'package:cellar/src/foundation/sort_in_turns.dart';
import 'package:test/test.dart';

import '../../tool/compat/api_2/encryptor.dart';
import '../../tool/compat/core/test_encryptor.dart';
import '../harness/bytes_by.dart';
import '../harness/test_seal_ciphers.dart';
import '../harness/timeouts.dart';
import 'blocking_battery.dart' show blockingTag, holdBytesLaw, holdObjectsLaw;

const int _large = 4 * 1024 * 1024;

void _useUpTheShare() {
  final clock = Stopwatch()..start();
  while (clock.elapsed < LoopShare.share * 2) {}
}

/// A length that no body has: 1 TiB. Written out, since a shift by 40 is 0 in
/// JavaScript.
const int _mostClaimed = 1099511627776;

Uint8List _data(int length) => bytesBy(length, (i) => i * 7 + 3);

/// Holds each piece to what it answers and to the pauses it makes.
void runInTurnsBattery() {
  group('LoopShare', () {
    // The clock starts at the first ask of an isolate.
    setUp(() async => LoopShare.due());

    test('a turn is due once the share is used up, and not before', () async {
      _useUpTheShare();
      final turn = LoopShare.due();
      expect(turn, isNotNull);
      await turn;
      expect(LoopShare.due(), isNull);
    }, timeout: t(10));

    test('of many small pieces every 256th asks', () async {
      _useUpTheShare();
      final asked = [
        for (var i = 0; i < 1024; i++)
          if (LoopShare.dueAt(i) case final turn?) (i, turn),
      ];
      expect([for (final (i, _) in asked) i], [255, 511, 767, 1023]);
      await Future.wait([for (final (_, turn) in asked) turn]);
    }, timeout: t(10));

    test('the turn lets an event that waits come first', () async {
      var came = false;
      unawaited(eventLoopTurn().then((_) => came = true));
      _useUpTheShare();
      await LoopShare.due();
      expect(came, isTrue);
    }, timeout: t(10));
  });

  group('large bytes in slices', () {
    test('the sum, the copy and the join are those of the whole', () async {
      for (final length in [0, 1, 65535, 65536, 65537, 200000]) {
        final bytes = _data(length);
        final want = Crc32.of(bytes);
        final summed = Crc32();
        await addInTurns(summed, bytes);
        expect(summed.value, want, reason: '$length');

        final copied = Crc32();
        final from = length ~/ 3;
        final part = Uint8List.sublistView(bytes, from);
        expect(await copyInTurns(bytes, from, length, copied), part);
        expect(copied.value, Crc32.of(part), reason: '$length');

        expect(
          await joinInTurns([
            Uint8List.sublistView(bytes, 0, from),
            Uint8List.sublistView(bytes, from),
          ]),
          bytes,
        );
      }
      expect(await joinInTurns([]), isEmpty);
    }, timeout: t(10));

    test('the sum of a copy is of the copy when the list changes in a '
        'turn', () async {
      final bytes = _data(_large);
      final crc = Crc32();
      var over = false;
      final copying = copyInTurns(
        bytes,
        0,
        _large,
        crc,
      ).whenComplete(() => over = true);
      while (!over) {
        bytes.fillRange(0, 1000, 0);
        bytes.fillRange(_large - 1000, _large, 0);
        await eventLoopTurn();
      }
      expect(Crc32.of(await copying), crc.value);
    }, timeout: t(10));

    test('zeros are written over every byte, and over no byte beside', () {
      for (final (length, make) in [
        for (final length in [0, 1, 32, 65536, 65537, 200000]) ...[
          (length, Uint8List.new),
          (length, newChunkBuffer),
        ],
      ]) {
        final around = make(length + 2)..fillRange(0, length + 2, 9);
        overwrite(Uint8List.sublistView(around, 1, length + 1));
        expect(around.first, 9);
        expect(around.last, 9);
        expect(around.where((byte) => byte != 0), hasLength(2));
      }
    }, timeout: t(10));
  });

  group('sortInTurns', () {
    test('answers what List.sort does, for every number of runs', () async {
      final random = Random(7);
      for (final length in [
        0,
        1,
        sortRunLength - 1,
        sortRunLength,
        sortRunLength + 1,
        5 * sortRunLength + 3,
      ]) {
        final names = [
          for (var i = 0; i < length; i++) '${random.nextInt(1 << 30)}',
        ];
        final given = [...names];
        final sorted = await sortInTurns(names, (a, b) => a.compareTo(b));
        expect(names, given, reason: 'the given list stays as it is');
        expect(sorted, [...names]..sort(), reason: '$length names');
      }
    }, timeout: t(10));
  });

  test(
    'a sort holds the isolate no longer for more names',
    () async {
      await holdObjectsLaw('a sort of', (count) async {
        final random = Random(7);
        final names = [
          for (var i = 0; i < count; i++)
            'folder/${random.nextInt(1 << 30)}'.padRight(24, 'x'),
        ];
        return () => sortInTurns(names, (a, b) => a.compareTo(b));
      }, stores: (1024, 65536));
    },
    tags: blockingTag,
    timeout: t(20),
  );

  group('a body that grows', () {
    test('is the bytes of its pieces, whatever length was expected', () async {
      for (final expected in [0, 1, 1000, 200000, _mostClaimed]) {
        final random = Random(expected);
        final body = GrowingBytes(expected);
        final whole = BytesBuilder();
        for (var i = 0; i < 12; i++) {
          final piece = _data(random.nextInt(40000));
          await body.add(piece);
          whole.add(piece);
          overwrite(piece);
        }
        expect(await body.take(), whole.takeBytes(), reason: '$expected');
      }
      expect(await GrowingBytes(5).take(), isEmpty);
    }, timeout: t(20));

    test('makes no more than 16 MiB ahead of its pieces, and hands over the '
        'list it made', () async {
      final made = <Uint8List>[];
      debugGrowingPart = made.add;
      addTearDown(() => debugGrowingPart = null);
      final claimed = GrowingBytes(_mostClaimed);
      expect(made, isEmpty, reason: 'nothing before the first piece');
      await claimed.add(_data(10));
      expect(made.single, hasLength(16 * 1024 * 1024));
      made.clear();
      final exact = GrowingBytes(20);
      await exact.add(_data(10));
      await exact.add(_data(10));
      expect(exact.held.single, same(made.single));
      expect(await exact.take(), same(made.single));
      expect(exact.held, isEmpty);
    }, timeout: t(20));
  });

  group('the seal stream', () {
    test('a listener that cancels between two chunks ends the work: the '
        'source is cancelled and no chunk is sealed after it', () async {
      final key = await testOwnCipher.importKey(Uint8List(32));
      var sourceCancelled = false;
      final source = StreamController<List<int>>(
        onCancel: () => sourceCancelled = true,
      )..add(_data(16 * 65536));
      addTearDown(source.close);
      var chunks = 0;
      final enough = Completer<void>();
      final cancelled =
          sealStream(
            source.stream,
            cipher: testOwnCipher,
            chunkKey: key,
            chunkExponent: 16,
          ).listen((_) {
            if (++chunks == 3) enough.complete();
          });
      await enough.future;
      await cancelled.cancel();
      expect(sourceCancelled, isTrue);
      expect(chunks, lessThan(16));
      final then = chunks;
      for (var i = 0; i < 20; i++) {
        await eventLoopTurn();
      }
      expect(chunks, then);
    }, timeout: t(20));

    test('a listener that pauses during a turn gets no chunk until it goes '
        'on', () async {
      final key = await testOwnCipher.importKey(Uint8List(32));
      var chunks = 0;
      final done = Completer<void>();
      final listening = sealStream(
        Stream.value(_data(8 * 65536)),
        cipher: testOwnCipher,
        chunkKey: key,
        chunkExponent: 16,
      ).listen((_) => chunks++, onDone: done.complete);
      addTearDown(listening.cancel);
      while (chunks < 2) {
        await eventLoopTurn();
      }
      listening.pause();
      final then = chunks;
      for (var i = 0; i < 20; i++) {
        await eventLoopTurn();
      }
      expect(chunks, then);
      listening.resume();
      await done.future;
      expect(chunks, 9, reason: 'eight chunks and the end mark');
    }, timeout: t(20));

    test(
      'a cipher that answers at once holds the isolate no longer for more '
      'chunks',
      () async {
        final key = await quickCipher.importKey(Uint8List(32));
        await holdBytesLaw('the seal stream', (size) async {
          final bytes = _data(size);
          return () => sealStream(
            Stream.value(bytes),
            cipher: quickCipher,
            chunkKey: key,
            chunkExponent: 16,
          ).drain<void>();
        });
      },
      tags: blockingTag,
      timeout: t(20),
    );
  });

  test(
    'what 1.0.0 encrypted is read with a pause between two chunks',
    () async {
      final cipher = StreamCipher(compatEncryptionV2().encryptorFormat!);
      // The chunks hold 64 bytes, so there are 16,384 of them in 1 MiB.
      await holdBytesLaw('the read of what 1.0.0 encrypted', (size) async {
        final body = testEncryptBytes(_data(size), testEncryptionKey);
        return () => cipher.decrypting('a', Stream.value(body)).drain<void>();
      }, large: 1024 * 1024);
    },
    tags: blockingTag,
    timeout: t(20),
  );
}
