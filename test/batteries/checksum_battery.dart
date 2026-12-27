import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:test/test.dart';

import '../harness/bytes_by.dart';
import '../harness/hold.dart';
import '../harness/step_log.dart';
import '../harness/timeouts.dart';

/// A stack under test, and what the battery needs to look behind it.
typedef ChecksumStack = ({
  /// Opens one more backend over the stack's one store: two opened in a row
  /// see each other's objects, as a bucket reopened with another config does.
  StorageBackend Function({required bool checksum, required bool verifyReads})
  open,

  /// Changes one byte of the stored bytes of a key, keeping their length, and
  /// nothing else the stack stores: what a failing disk does.
  Future<void> Function(String key) corrupt,

  /// Holds the next read of a stored body (a disk read, a chunk record read)
  /// open until the hold is released; null for a stack that cannot reach one.
  Hold Function()? holdNextBodyRead,
});

const _bound = Duration(seconds: 10);
final Timeout _testTimeout = t(15);

Uint8List _pattern(int length, int salt) =>
    bytesBy(length, (i) => (i * 7 + salt) % 251);

/// The verifier a stack offers, which it must.
ObjectVerifier _verifier(StorageBackend backend) {
  final verifier = backend.capabilities.verifier;
  expect(verifier, isNotNull, reason: 'the stack offers a verifier');
  return verifier!;
}

/// A move as the scope does it: the backend's own when it offers one, else a
/// copy and a delete.
Future<void> _move(StorageBackend backend, String from, String to) async {
  final mover = backend.capabilities.mover;
  if (mover != null) return mover.move(from, to);
  await backend.copy(from, to);
  await backend.delete(from);
}

Future<void> _drain(Stream<List<int>> stream, List<int> into) async {
  await for (final chunk in stream) {
    into.addAll(chunk);
  }
}

/// How a checksum notices a changed byte, over one stack.
///
/// [checksIfMetadata] is true for a stack whose objects that carry a content
/// type or metadata hold a checksum although the bucket asked for none (the
/// filesystem, whose sidecar has one already). [encrypts] is true for a stack
/// under the encryption layer: its own checks may refuse a corrupted object
/// before the checksum does, so the scenarios that look at how many bytes a
/// stream delivered, or at an unchecked range, are left out.
void runChecksumBattery(
  String label,
  ChecksumStack Function() createStack, {
  bool checksIfMetadata = false,
  bool encrypts = false,
  bool holdsBodyReads = true,
}) {
  group('checksum over $label', () {
    late ChecksumStack stack;
    final data = _pattern(300, 3);
    // Under the encryption layer a changed byte may be found by the chunk's
    // own MAC before the checksum sees it.
    final Matcher damaged = encrypts
        ? anyOf(isA<CorruptedObjectError>(), isA<ChunkVerificationError>())
        : isA<CorruptedObjectError>();
    // The encryption layer's own marker is metadata, so an object over a
    // store whose metadata carries a checksum always holds one.
    final plainOutcome = encrypts && checksIfMetadata
        ? VerifyOutcome.verified
        : VerifyOutcome.noChecksum;

    StorageBackend open({bool checksum = true, bool verifyReads = false}) {
      final backend = stack.open(checksum: checksum, verifyReads: verifyReads);
      addTearDown(backend.dispose);
      return backend;
    }

    Future<VerifyOutcome> verify(StorageBackend backend, String key) =>
        _verifier(backend)
            .verify(key)
            .boundedStep(_bound, 'the checksum check finishes');

    setUp(() => stack = createStack());

    // What a write leaves of the record before it: a checksum is of one body,
    // and goes with it.
    group('a store reopened with the other setting:', () {
      final others = {
        'the same size': _pattern(300, 90),
        'another size': _pattern(170, 90),
        'the same bytes': data,
      };
      const described = WriteOptions(
        contentType: 'text/plain',
        metadata: {'k': 'v'},
      );

      /// Runs [act] on a backend that is disposed after it.
      Future<void> during(
        bool checksum,
        Future<void> Function(StorageBackend backend) act,
      ) async {
        final backend = stack.open(checksum: checksum, verifyReads: false);
        try {
          await act(backend);
        } finally {
          await backend.dispose();
        }
      }

      /// The object at `a` is [body], and no check calls it damaged.
      Future<VerifyOutcome> intact(Uint8List body, String what) async {
        final backend = stack.open(checksum: true, verifyReads: true);
        try {
          expect(await backend.read('a'), body, reason: what);
          final streamed = <int>[];
          await _drain(backend.readStream('a'), streamed);
          expect(streamed, body, reason: what);
          return await verify(backend, 'a');
        } finally {
          await backend.dispose();
        }
      }

      for (final MapEntry(key: size, value: next) in others.entries) {
        final changes =
            <String, Future<void> Function(StorageBackend, WriteOptions)>{
              'write': (backend, options) => backend.write('a', next, options),
              'writeStream': (backend, options) =>
                  backend.writeStream('a', Stream.value(next), options),
              'copy': (backend, options) async {
                await backend.write('b', next, options);
                await backend.copy('b', 'a');
              },
              'move': (backend, options) async {
                await backend.write('b', next, options);
                await _move(backend, 'b', 'a');
              },
            };
        for (final MapEntry(key: how, value: change) in changes.entries) {
          test('a $how of $size with no checksum over an object that has one is '
              'whole, and a later one with a checksum is checked', () async {
            for (final options in [const WriteOptions(), described]) {
              for (final before in [const WriteOptions(), described]) {
                final what =
                    'metadata before ${before.metadata}, now '
                    '${options.metadata}';
                await during(true, (b) => b.write('a', data, before));
                await during(false, (b) => change(b, options));
                expect(
                  await intact(next, what),
                  options.metadata.isEmpty ? plainOutcome : isNotNull,
                  reason: what,
                );
                // Once more, over an object that has none, and a change of its
                // metadata alone.
                await during(false, (b) => change(b, options));
                await during(
                  false,
                  (b) => b.replaceMetadata('a', metadata: const {'n': '1'}),
                );
                await intact(next, what);

                await during(true, (b) => change(b, options));
                expect(await intact(next, what), VerifyOutcome.verified);
                await stack.corrupt('a');
                final backend = open();
                await expectLater(verify(backend, 'a'), throwsA(damaged));
                await backend.dispose();
              }
            }
          }, timeout: t(40));
        }
      }
    });

    group('with the checksum on', () {
      test('write is verified', () async {
        final backend = open();
        await backend.write('a', data);
        expect(await verify(backend, 'a'), VerifyOutcome.verified);
      }, timeout: _testTimeout);

      test('writeStream is verified', () async {
        final backend = open();
        await backend.writeStream(
          'a',
          Stream.fromIterable([
            data.sublist(0, 100),
            data.sublist(100, 101),
            data.sublist(101),
          ]),
        );
        expect(await verify(backend, 'a'), VerifyOutcome.verified);
      }, timeout: _testTimeout);

      test('an empty object is verified', () async {
        final backend = open();
        await backend.write('e', Uint8List(0));
        expect(await verify(backend, 'e'), VerifyOutcome.verified);
        await backend.writeStream('s', const Stream<List<int>>.empty());
        expect(await verify(backend, 's'), VerifyOutcome.verified);
      }, timeout: _testTimeout);

      test('copy and move are verified', () async {
        final backend = open();
        await backend.write(
          'a',
          data,
          const WriteOptions(contentType: 'text/plain', metadata: {'k': 'v'}),
        );
        await backend.copy('a', 'b');
        expect(await verify(backend, 'b'), VerifyOutcome.verified);
        await _move(backend, 'b', 'c');
        expect(await verify(backend, 'c'), VerifyOutcome.verified);
        expect(await backend.exists('b'), isFalse);
        expect(await backend.read('c'), data);
      }, timeout: _testTimeout);

      test(
        'copy and move of an object with no metadata are verified',
        () async {
          final backend = open();
          await backend.write('a', data);
          await backend.copy('a', 'b');
          expect(await verify(backend, 'b'), VerifyOutcome.verified);
          await _move(backend, 'b', 'c');
          expect(await verify(backend, 'c'), VerifyOutcome.verified);
        },
        timeout: _testTimeout,
      );

      test('replaceMetadata, to something and to nothing, keeps the object '
          'verified', () async {
        final backend = open();
        await backend.write('a', data);
        await backend.replaceMetadata(
          'a',
          contentType: 'text/plain',
          metadata: {'k': 'v'},
        );
        expect(await verify(backend, 'a'), VerifyOutcome.verified);
        await backend.replaceMetadata('a');
        expect(await verify(backend, 'a'), VerifyOutcome.verified);
      }, timeout: _testTimeout);

      test('the checksum is never shown in head', () async {
        final backend = open();
        await backend.write(
          'a',
          data,
          const WriteOptions(contentType: 'text/plain', metadata: {'k': 'v'}),
        );
        expect((await backend.head('a'))!.metadata, {'k': 'v'});
        final page = await backend.listPage('', limit: 10);
        expect([for (final e in page.entries) e.key], ['a']);
        await backend.replaceMetadata('a', metadata: {'k2': 'v2'});
        expect((await backend.head('a'))!.metadata, {'k2': 'v2'});
      }, timeout: _testTimeout);

      test('verify of a missing key is a ObjectNotFoundError', () async {
        final backend = open();
        await expectLater(
          verify(backend, 'nope'),
          throwsA(isA<ObjectNotFoundError>()),
        );
      }, timeout: _testTimeout);

      test('a changed byte is a CorruptedObjectError, and head, listPage and '
          'readRange behave as before', () async {
        final backend = open();
        await backend.write(
          'a',
          data,
          const WriteOptions(contentType: 'text/plain', metadata: {'k': 'v'}),
        );
        final before = await backend.head('a');
        final listed = await backend.listPage('', limit: 10);
        await stack.corrupt('a');

        await expectLater(
          verify(backend, 'a'),
          throwsA(
            isA<CorruptedObjectError>().having(
              (e) => e.cause.toString(),
              'cause',
              allOf(contains('stored'), contains('kept')),
            ),
          ),
        );
        final after = await backend.head('a');
        expect(after?.size, before?.size);
        expect(after?.contentType, before?.contentType);
        expect(after?.metadata, before?.metadata);
        final listedAfter = await backend.listPage('', limit: 10);
        expect(
          [for (final e in listedAfter.entries) e.key],
          [for (final e in listed.entries) e.key],
        );
        if (!encrypts) {
          final range = await backend.readRange('a', start: 0, length: 300);
          expect(range.length, data.length);
          var differing = 0;
          for (var i = 0; i < data.length; i++) {
            if (range[i] != data[i]) differing++;
          }
          expect(
            differing,
            1,
            reason: 'the range read hands out what is there',
          );
        }
      }, timeout: _testTimeout);
    });

    group('with no checksum asked for', () {
      test('an object with no metadata is ${plainOutcome.name}', () async {
        final backend = open(checksum: false);
        await backend.write('a', data);
        expect(await verify(backend, 'a'), plainOutcome);
        await backend.writeStream('s', Stream.value(data));
        expect(await verify(backend, 's'), plainOutcome);
        await stack.corrupt('a');
        if (plainOutcome == VerifyOutcome.verified) {
          await expectLater(
            verify(backend, 'a'),
            throwsA(isA<CorruptedObjectError>()),
          );
        } else {
          expect(
            await verify(backend, 'a'),
            VerifyOutcome.noChecksum,
            reason: 'nothing was checked, so nothing was found',
          );
        }
      }, timeout: _testTimeout);

      test(
        checksIfMetadata
            ? 'an object with metadata is verified, and a changed byte is '
                  'found'
            : 'an object with metadata is noChecksum',
        () async {
          final backend = open(checksum: false);
          await backend.write(
            'a',
            data,
            const WriteOptions(contentType: 'text/plain', metadata: {'k': 'v'}),
          );
          if (!checksIfMetadata) {
            expect(await verify(backend, 'a'), VerifyOutcome.noChecksum);
            return;
          }
          expect(await verify(backend, 'a'), VerifyOutcome.verified);
          await stack.corrupt('a');
          await expectLater(
            verify(backend, 'a'),
            throwsA(isA<CorruptedObjectError>()),
          );
        },
        timeout: _testTimeout,
      );
    });

    group('when the flag changes over a store', () {
      test('objects written before it is on are noChecksum, and a rewrite '
          'makes them verified', () async {
        final off = open(checksum: false);
        await off.write('a', data);
        final on = open();
        expect(await verify(on, 'a'), plainOutcome);
        await on.write('a', data);
        expect(await verify(on, 'a'), VerifyOutcome.verified);
      }, timeout: _testTimeout);

      test('objects stored with it still verify once it is off', () async {
        final on = open();
        await on.write('a', data);
        final off = open(checksum: false);
        expect(await verify(off, 'a'), VerifyOutcome.verified);
        await stack.corrupt('a');
        await expectLater(
          verify(off, 'a'),
          throwsA(isA<CorruptedObjectError>()),
        );
      }, timeout: _testTimeout);
    });

    group('with verifyReads on', () {
      test('an intact object reads as before', () async {
        final backend = open(verifyReads: true);
        await backend.write('a', data);
        expect(await backend.read('a'), data);
        final streamed = <int>[];
        await _drain(backend.readStream('a'), streamed);
        expect(streamed, data);
      }, timeout: _testTimeout);

      test('a changed byte makes read throw', () async {
        final backend = open(verifyReads: true);
        await backend.write('a', data);
        await stack.corrupt('a');
        await expectLater(backend.read('a'), throwsA(damaged));
      }, timeout: _testTimeout);

      test('a changed byte makes readStream end with the error after its '
          'bytes', () async {
        final backend = open(verifyReads: true);
        await backend.write('a', data);
        await stack.corrupt('a');
        final seen = <int>[];
        Object? error;
        try {
          await _drain(backend.readStream('a'), seen);
        } on Object catch (e) {
          error = e;
        }
        expect(error, damaged);
        if (!encrypts) {
          expect(seen.length, data.length, reason: 'the bytes came first');
        }
      }, timeout: _testTimeout);

      test('readRange is not checked', () async {
        final backend = open(verifyReads: true);
        await backend.write('a', data);
        await stack.corrupt('a');
        if (encrypts) return;
        final range = await backend.readRange('a', start: 0, length: 300);
        expect(range.length, data.length);
        expect(range, isNot(data));
      }, timeout: _testTimeout);

      test('an object with no checksum reads as before', () async {
        final backend = open(checksum: false, verifyReads: true);
        await backend.write('a', data);
        expect(await backend.read('a'), data);
        await stack.corrupt('a');
        if (encrypts) return;
        final read = await backend.read('a');
        expect(read.length, data.length);
        expect(read, isNot(data));
        final streamed = <int>[];
        await _drain(backend.readStream('a'), streamed);
        expect(streamed.length, data.length);
      }, timeout: _testTimeout);
    });

    if (holdsBodyReads) {
      group('while the key is overwritten', () {
        final other = _pattern(257, 9);

        test('verify raises no CorruptedObjectError', () async {
          final backend = open();
          await backend.write('k', data);
          final hold = stack.holdNextBodyRead!();
          final pending = verify(backend, 'k');
          await hold.reached.boundedStep(
            _bound,
            'the held call reaches its hold',
          );
          await backend.write('k', other);
          hold.release();
          expect(await pending, VerifyOutcome.verified);
        }, timeout: _testTimeout);

        test('a verified read returns one whole object', () async {
          final backend = open(verifyReads: true);
          await backend.write('k', data);
          final hold = stack.holdNextBodyRead!();
          final pending = backend.read('k');
          await hold.reached.boundedStep(
            _bound,
            'the held call reaches its hold',
          );
          await backend.write('k', other);
          hold.release();
          expect(
            await pending.boundedStep(_bound, 'the pending call finishes'),
            anyOf(equals(data), equals(other)),
          );
        }, timeout: _testTimeout);

        test('a verified stream ends normally with one whole object', () async {
          final backend = open(verifyReads: true);
          await backend.write('k', data);
          final hold = stack.holdNextBodyRead!();
          final seen = <int>[];
          final pending = _drain(backend.readStream('k'), seen);
          await hold.reached.boundedStep(
            _bound,
            'the held call reaches its hold',
          );
          await backend.write('k', other);
          hold.release();
          await pending.boundedStep(_bound, 'the pending call finishes');
          expect(seen, anyOf(equals(data), equals(other)));
        }, timeout: _testTimeout);
      });
    }
  });
}
