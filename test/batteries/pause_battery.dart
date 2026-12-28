/// What other code may do while a call pauses between two slices of a large
/// body: change the buffer it gave, dispose, write or delete the same key,
/// cancel the stream. Each happens after a different number of turns, so it
/// meets the call before, inside and after its pauses. Every ask for a turn is
/// given one: a fast machine sums the whole body within one share of the event
/// loop, and a call that never pauses would pass every check here.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/cellar.dart';
import 'package:cellar/src/foundation/event_loop/event_loop.dart';
import 'package:cellar/src/foundation/event_loop/loop_share.dart';
import 'package:test/test.dart';

import '../harness/bytes_by.dart';
import '../harness/test_encryption.dart';
import '../harness/test_seal_ciphers.dart';
import '../harness/timeouts.dart';
import 'blocking_battery.dart' show BlockingStore, partStoreOfTurns;

/// Large enough for several slices and several parts on every store.
const int _length = 5 * 1024 * 1024 + 17;

const List<int> _turns = [0, 1, 2, 5, 15, 60];

Uint8List _body(int seed) => bytesBy(_length, (i) => i * 7 + seed);

bool _is(Uint8List bytes, int seed) {
  if (bytes.length != _length) return false;
  for (var i = 0; i < _length; i++) {
    if (bytes[i] != (i * 7 + seed) & 0xFF) return false;
  }
  return true;
}

Future<void> _after(int turns) async {
  for (var i = 0; i < turns; i++) {
    await eventLoopTurn();
  }
}

/// Registers the checks over the stores that [create] makes, which keep a
/// checksum of every object and check it at every read.
void runPauseBattery(String label, Future<BlockingStore> Function() create) {
  for (final encrypted in [false, true]) {
    CellarEncryption? encryption() => encrypted
        ? testEncryption(cipher: quickCipher, chunkSize: 64 * 1024)
        : null;
    Future<(BlockingStore, Cellar)> opened() async {
      final store = await create();
      final cellar = store(encryption: encryption());
      await cellar.open();
      return (store, cellar);
    }

    group(
      'while a call pauses, over $label${encrypted ? ', encrypted' : ''}',
      () {
        var pauses = 0;
        setUp(() => debugEveryAskTurns = () => pauses++);
        tearDown(() => debugEveryAskTurns = null);

        test('it does pause', () async {
          final (_, cellar) = await opened();
          final bytes = _body(1);
          for (final (name, call) in <(String, Future<void> Function())>[
            ('write', () => cellar.write('a', bytes)),
            ('writeStream', () => cellar.writeStream('a', Stream.value(bytes))),
            ('read', () => cellar.read('a')),
          ]) {
            pauses = 0;
            await call();
            // All but the last of the [_turns] end inside the call.
            expect(pauses, greaterThan(_turns[4]), reason: name);
          }
        }, timeout: t(30));

        test('the caller changes the buffer it gave: the stored checksum is of '
            'the stored bytes', () async {
          final (_, cellar) = await opened();
          for (final stream in [false, true]) {
            final bytes = _body(1);
            var over = false;
            final writing =
                (stream
                        ? cellar.writeStream('a', Stream.value(bytes))
                        : cellar.write('a', bytes))
                    .whenComplete(() => over = true);
            for (var round = 0; !over; round++) {
              bytes.fillRange(0, 5000, round);
              bytes.fillRange(_length ~/ 2, _length ~/ 2 + 5000, round);
              bytes.fillRange(_length - 5000, _length, round);
              await eventLoopTurn();
            }
            await writing;
            expect(await cellar.verify('a'), VerifyOutcome.verified);
            expect(await cellar.read('a'), hasLength(_length));
          }
        }, timeout: t(30));

        test('another write of the key: one of the two bodies is there, '
            'whole', () async {
          final (_, cellar) = await opened();
          for (final turns in _turns) {
            final first = cellar.write('a', _body(1));
            await _after(turns);
            final second = cellar.writeStream('a', Stream.value(_body(2)));
            await Future.wait([first, second]);
            final read = await cellar.read('a');
            expect(
              _is(read, 1) || _is(read, 2),
              isTrue,
              reason: '$turns turns',
            );
          }
        }, timeout: t(30));

        test('a delete of the key: the new body is there whole, or '
            'nothing', () async {
          final (_, cellar) = await opened();
          for (final turns in _turns) {
            await cellar.write('a', _body(1));
            final writing = cellar.write('a', _body(2));
            await _after(turns);
            final deleting = cellar.delete('a');
            await Future.wait([writing, deleting]);
            if (await cellar.exists('a')) {
              expect(_is(await cellar.read('a'), 2), isTrue);
            }
          }
        }, timeout: t(30));

        test('a delete and a write while the key is read: the read is of one '
            'body, whole', () async {
          final (_, cellar) = await opened();
          for (final turns in _turns) {
            await cellar.write('a', _body(1));
            final reading = cellar.read('a');
            await _after(turns);
            final writing = cellar.write('a', _body(2));
            final read = await reading;
            await writing;
            expect(
              _is(read, 1) || _is(read, 2),
              isTrue,
              reason: '$turns turns',
            );
          }
        }, timeout: t(30));

        test('a dispose: the write ends, and the next open finds a whole '
            'body', () async {
          final (store, first) = await opened();
          await first.write('a', _body(1));
          await first.dispose();
          for (final turns in _turns) {
            final cellar = store(encryption: encryption());
            await cellar.open();
            var landed = true;
            final writing = cellar
                .write('a', _body(2))
                .then<void>(
                  (_) {},
                  onError: (Object _) {
                    landed = false;
                  },
                );
            await _after(turns);
            await cellar.dispose();
            await writing;
            final next = store(encryption: encryption());
            await next.open();
            final read = await next.read('a');
            expect(_is(read, 2) || (!landed && _is(read, 1)), isTrue);
            expect(await next.verify('a'), VerifyOutcome.verified);
            await next.write('a', _body(1));
            await next.dispose();
          }
        }, timeout: t(30));

        test('a cancel of a stream that is read: the cancel ends, and the key '
            'can be written and deleted', () async {
          final (_, cellar) = await opened();
          for (final turns in _turns) {
            await cellar.write('a', _body(1));
            final listening = cellar.readStream('a').listen((_) {});
            await _after(turns);
            await listening.cancel();
            await cellar.write('a', _body(2));
            expect(_is(await cellar.read('a'), 2), isTrue);
            await cellar.delete('a');
            expect(await cellar.exists('a'), isFalse);
          }
        }, timeout: t(30));

        test(
          'an error of the source: the write fails with it, and the old body '
          'stays',
          () async {
            final (_, cellar) = await opened();
            await cellar.write('a', _body(1));
            Stream<List<int>> source() async* {
              yield _body(2);
              throw StateError('the source broke');
            }

            await expectLater(
              cellar.writeStream('a', source()),
              throwsA(isA<StateError>()),
            );
            expect(_is(await cellar.read('a'), 1), isTrue);
          },
          timeout: t(30),
        );
      },
    );
  }
}

/// The checks over the part store engine.
void runPartStorePauseBattery() =>
    runPauseBattery('PartStoreBackend', partStoreOfTurns);
