/// A method that answers a stream may throw from the call, or give its error as
/// the first event of the stream: the contract allows both. Every layer of a
/// cellar, over a store of each kind, tells its caller the same and leaves
/// nothing behind. Platform-blind: runs on the store it is given.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:cellar/src/cellar/cellar.dart' show cellarOpenPassesIdle;
import 'package:cellar/src/decorators/chunked_upgrade/chunked_backend_upgrade.dart';
import 'package:cellar/src/foundation/event_loop/event_loop.dart';
import 'package:cellar/src/rules/key_validation.dart' show isStateKey;
import 'package:test/test.dart';

import '../harness/bytes_by.dart';
import '../harness/capability_wrapper.dart';
import '../harness/heard_by_zone.dart';
import '../harness/step_log.dart';
import '../harness/test_encryption.dart';
import '../harness/test_seal_ciphers.dart';
import '../harness/timeouts.dart';

/// A store under test, and the names of what it holds: its objects, and
/// anything of theirs that is not an object, as a temp file or the parts that no
/// object names. What cellar keeps for itself is left out.
typedef StreamErrorStore = ({
  StorageBackend store,
  Future<Iterable<String>> Function() holds,
});

enum _Place { call, stream }

/// A store whose stream methods answer as a disposed store does, once [armed],
/// at the [_place] it is made for.
final class _Ends extends CapabilityWrapper {
  _Ends(super.inner, this._place) : super(passesOn: true);

  final _Place _place;
  bool armed = false;

  /// Whether only the reads of a body end so, and a walk goes on.
  bool bodiesOnly = false;

  /// How often it told.
  int told = 0;

  Stream<T> _tell<T>() {
    told++;
    final error = StateError('the store has been disposed');
    return switch (_place) {
      _Place.call => throw error,
      _Place.stream => Stream.error(error),
    };
  }

  @override
  Stream<List<int>> readStream(String key) =>
      armed && !isStateKey(key) ? _tell() : super.readStream(key);

  @override
  Stream<ObjectEntry> walk(String prefix, {bool withInfo = false}) =>
      armed && !bodiesOnly ? _tell() : super.walk(prefix, withInfo: withInfo);
}

/// AES-256-GCM that counts the imported keys nobody has disposed.
final class _Counts implements SealCipher {
  int live = 0;

  @override
  int get id => testAes256Gcm.id;

  @override
  int get nonceLength => testAes256Gcm.nonceLength;

  @override
  Future<CipherKey> importKey(Uint8List keyBytes) async {
    final key = await testAes256Gcm.importKey(keyBytes);
    live++;
    return _Key(this, key);
  }

  @override
  FutureOr<Uint8List> seal(
    CipherKey cipherKey,
    Uint8List nonce,
    Uint8List plaintext,
    Uint8List associatedData,
  ) => testAes256Gcm.seal(
    (cipherKey as _Key).of,
    nonce,
    plaintext,
    associatedData,
  );

  @override
  FutureOr<Uint8List> open(
    CipherKey cipherKey,
    Uint8List nonce,
    Uint8List sealed,
    Uint8List associatedData,
  ) =>
      testAes256Gcm.open((cipherKey as _Key).of, nonce, sealed, associatedData);
}

final class _Key implements CipherKey {
  _Key(this._cipher, this.of);

  final _Counts _cipher;
  final CipherKey of;

  @override
  void dispose() {
    _cipher.live--;
    of.dispose();
  }
}

Uint8List _bytes(int length, [int seed = 3]) =>
    bytesBy(length, (i) => (i * 7 + seed) % 251);

/// Long enough for several chunks, so a body is read as a stream.
final Uint8List _long = _bytes(9000);

/// A cellar over the two stores of one kind, and the buckets it has.
typedef _Stack = ({Cellar cellar, _Counts cipher, List<StorageBackend> layers});

/// What a layer stack is, with the calls that reach a stream of the store
/// below. `null` for a stack that the store cannot carry.
typedef _Case = ({
  FutureOr<_Stack?> Function(_Ends one, _Ends two) build,
  Map<String, _Call> calls,
});

/// A call under test. One that reads a body answers it with the bytes that were
/// stored, and every other one answers null.
typedef _Call = Future<_Body?> Function(Cellar cellar);

typedef _Body = ({List<int> got, List<int> stored});

Future<_Body> _body(FutureOr<List<int>> got, List<int> stored) async =>
    (got: await got, stored: stored);

Future<List<int>> _whole(Stream<List<int>> stream) async => [
  await for (final piece in stream) ...piece,
];

Future<_Body?> _nothing(Future<Object?> call) async {
  await call;
  return null;
}

Future<void> _drain(Stream<Object?> Function() open) async {
  await for (final _ in open()) {}
}

/// Runs every case over the stores [create] makes.
void runStreamErrorPlaceBattery(
  String label,
  FutureOr<StreamErrorStore> Function() create,
) {
  final reads = <String, _Call>{
    'readStream': (c) => _body(_whole(c.readStream('k')), _long),
    'readStream of a plain object': (c) =>
        _body(_whole(c.readStream('plain')), _long),
    'walk': (c) => _nothing(_drain(() => c.walk(''))),
    'walk with info': (c) => _nothing(_drain(() => c.walk('', withInfo: true))),
  };
  final transfers = <String, _Call>{
    'copy to another bucket': (c) =>
        _nothing(c.copy('k', 'd', toBucket: 'two')),
    'move to another bucket': (c) =>
        _nothing(c.move('k', 'd', toBucket: 'two')),
    'copyPrefix to another bucket': (c) =>
        _nothing(c.copyPrefix('k', 'd', toBucket: 'two')),
    'moveBucket': (c) =>
        _nothing(c.moveBucket(fromBucket: 'one', toBucket: 'two')),
  };
  final inside = <String, _Call>{
    'read': (c) => _body(c.read('k'), _long),
    'readRange': (c) => _body(
      c.readRange('k', start: 100, length: 8000),
      _long.sublist(100, 8100),
    ),
    'copy': (c) => _nothing(c.copy('k', 'd')),
    'copy onto itself': (c) => _nothing(c.copy('k', 'k')),
    'move': (c) => _nothing(c.move('k', 'd')),
    'list': (c) => _nothing(c.list('')),
    'storedBytes': (c) => _nothing(c.storedBytes()),
    // Its answer is a handle, whose bytes only the platform can read.
    'materialize': (c) async {
      await (await c.materialize('k')).dispose();
      return null;
    },
    'a pass': (c) => _nothing(c.runLifecycle()),
    'shrinkTo': (c) => _nothing(c.shrinkTo(0)),
  };
  final all = {...reads, ...transfers, ...inside};
  // An object of 1.0.0 that the drain leaves where it is, since the current
  // store holds one below it: its body is chunks of the old store.
  final old = <String, _Call>{
    'readStream of an old object': (c) =>
        _body(_whole(c.readStream('old')), _bytes(10)),
    'read of an old object': (c) => _body(c.read('old'), _bytes(10)),
    'readRange of an old object': (c) => _body(
      c.readRange('old', start: 2, length: 5),
      _bytes(10).sublist(2, 7),
    ),
    'copy of an old object': (c) => _nothing(c.copy('old', 'd')),
    'move of an old object': (c) => _nothing(c.move('old', 'd')),
  };
  // What the lifecycle told of the calls of one run.
  final failures = <String>[];

  Cellar cellarOver(
    Map<String, StorageBackend> buckets, {
    String? keyPrefix,
    CellarEncryption? encryption,
    Map<String, EncryptionMode>? modes,
  }) => Cellar.withBackends(
    buckets,
    defaultBucket: 'one',
    keyPrefix: keyPrefix,
    encryption: encryption,
    encryptionModes: modes,
    lifecycles: const {
      'one': Lifecycle(
        maxAge: Duration(days: 1000),
        maxBytes: 1 << 30,
        runInterval: Duration(days: 30),
      ),
    },
    onLifecycleError: (failure) => failures.add('$failure'),
    // One time for the whole run: a pass after the first has nothing new to
    // save. See where the stores are armed.
    trustedNow: () async => DateTime.utc(2030),
  );

  Future<_Stack> stackOf(
    Cellar cellar, {
    _Counts? cipher,
    List<StorageBackend> layers = const [],
  }) async => (cellar: cellar, cipher: cipher ?? _Counts(), layers: layers);

  CellarEncryption encryptionOf(_Counts cipher) =>
      testEncryption(cipher: cipher, encryptorFormat: testEncryptorFormat());

  final cases = <String, _Case>{
    'the facade': (
      build: (one, two) => stackOf(cellarOver({'one': one, 'two': two})),
      calls: all,
    ),
    'a key prefix': (
      build: (one, two) =>
          stackOf(cellarOver({'one': one, 'two': two}, keyPrefix: 'u')),
      calls: all,
    ),
    'a ForwardingBackend': (
      build: (one, two) => stackOf(
        cellarOver({
          'one': CapabilityWrapper(one, passesOn: true),
          'two': ForwardingBackend(two),
        }),
      ),
      calls: all,
    ),
    'encryption': (
      build: (one, two) {
        final cipher = _Counts();
        return stackOf(
          cellarOver(
            {'one': one, 'two': two},
            encryption: encryptionOf(cipher),
            modes: const {
              'one': EncryptionMode.byDefault,
              'two': EncryptionMode.byDefault,
            },
          ),
          cipher: cipher,
        );
      },
      calls: all,
    ),
    'a bucket of mode none beside encryption': (
      build: (one, two) {
        final cipher = _Counts();
        return stackOf(
          cellarOver(
            {'one': one, 'two': two},
            encryption: encryptionOf(cipher),
            modes: const {
              'one': EncryptionMode.none,
              'two': EncryptionMode.byDefault,
            },
          ),
          cipher: cipher,
        );
      },
      calls: all,
    ),
    'the upgrade of a chunk store': (
      build: (one, two) async {
        await two.write('old__g0__c0', _bytes(10));
        await two.write(
          'old__manifest',
          Uint8List(0),
          const WriteOptions(
            metadata: {'generation': '0', 'chunkCount': '1', 'totalSize': '10'},
          ),
        );
        await one.write('old/x', _bytes(10));
        final layer = ChunkedBackendUpgrade(oldStore: two, current: one);
        await chunkedBackendUpgradeDrained(layer);
        return stackOf(cellarOver({'one': layer}), layers: [layer]);
      },
      calls: {...reads, ...inside, ...old},
    ),
  };

  group('the place of an error of a stream, over $label:', () {
    /// Runs [act] over stores that tell at each place, and expects the same of
    /// both, met by each.
    void bothPlaces(
      String name,
      Future<Object?> Function(
        List<_Ends> ends,
        Future<Iterable<String>> Function() held,
      )
      act,
    ) => test(name, () async {
      final answers = <Object?>[];
      for (final place in _Place.values) {
        final made = [await create(), await create()];
        final ends = [for (final m in made) _Ends(m.store, place)];
        addTearDown(() async {
          for (final m in made) {
            await m.store.dispose();
          }
        });
        answers.add(
          await act(
            ends,
            () async => [for (final m in made) ...await m.holds()],
          ),
        );
        expect(ends.first.told + ends.last.told, greaterThan(0));
      }
      expect(answers.last, answers.first);
    }, timeout: t(40));

    bothPlaces('the open of an encrypted bucket, and one more after it', (
      ends,
      held,
    ) async {
      final cipher = _Counts();
      final cellar = cellarOver({
        'one': ends.first,
      }, encryption: encryptionOf(cipher));
      ends.first.armed = true;
      Object? told;
      try {
        await cellar.open();
      } on Object catch (error) {
        told = '${error.runtimeType}: $error';
      }
      ends.first.armed = false;
      await cellar.open();
      await cellar.write('k', _long);
      expect(await cellar.read('k'), _long);
      await cellar.delete('k');
      await cellar.dispose();
      expect(cipher.live, 0);
      expect(await held(), isEmpty);
      return told;
    });

    for (final bodiesOnly in [false, true]) {
      bothPlaces('the drain of a chunk store that cannot '
          '${bodiesOnly ? 'read its copy' : 'walk'}', (ends, held) async {
        final [current, old] = ends;
        await old.write('m__g0__c0', _bytes(10));
        await old.write(
          'm__manifest',
          Uint8List(0),
          const WriteOptions(
            metadata: {'generation': '0', 'chunkCount': '1', 'totalSize': '10'},
          ),
        );
        for (final end in [current, if (!bodiesOnly) old]) {
          end
            ..bodiesOnly = bodiesOnly
            ..armed = true;
        }
        // A fault of the program ends the drain, and the zone the layer was made
        // in hears it. Every call works on, and the layer can be disposed.
        var told = '';
        final heard = await heardByZone(() async {
          final layer = ChunkedBackendUpgrade(oldStore: old, current: current);
          while (current.told + old.told == 0) {
            await eventLoopTurn();
          }
          await eventLoopTurn();
          current.armed = old.armed = false;
          expect(await layer.read('m'), _bytes(10));
          await layer.delete('m');
          try {
            await layer.dispose();
          } on StateError catch (error) {
            told = '$error';
          }
          await layer.dispose();
          await expectLater(layer.read('m'), throwsStateError);
        });
        final next = ChunkedBackendUpgrade(oldStore: old, current: current);
        await chunkedBackendUpgradeDrained(next);
        await next.dispose();
        expect(await held(), isEmpty);
        return '$told, heard ${heard.toSet()}';
      });
    }

    for (final MapEntry(key: name, value: stack) in cases.entries) {
      for (final MapEntry(key: call, value: run) in stack.calls.entries) {
        test('$name: $call', () async {
          /// What the call gave, what it left, and whether it met the error.
          Future<({String outcome, bool met})> over(_Place place) async {
            final made = [await create(), await create()];
            final [one, two] = [for (final m in made) _Ends(m.store, place)];
            final built = (await stack.build(one, two))!;
            final (:cellar, :cipher, :layers) = built;
            var open = true;
            Future<void> close() async {
              if (!open) return;
              open = false;
              await cellar.dispose();
              for (final layer in layers) {
                await layer.dispose();
              }
            }

            addTearDown(() async {
              await close();
              for (final m in made) {
                await m.store.dispose();
              }
            });
            await cellar.open();
            // A pass saves the bucket's record after it has ended, and nobody
            // waits for that. Over a chunk store the save walks the old store:
            // in an armed one it would meet the error in the call's place. The
            // save of the open's pass is under way once that pass has ended, a
            // bucket runs one job at a time, so the pass below ends after it,
            // and starts none of its own.
            await cellarOpenPassesIdle(cellar);
            await cellar.write('k', _long, metadata: const {'n': '1'});
            await cellar.write('plain', _long, encrypt: false);
            await cellar.runLifecycle();
            Future<Set<String>> held() async => {
              for (final (i, m) in made.indexed)
                for (final name in await m.holds()) '$i $name',
            };
            final before = await held();
            final keysBefore = cipher.live;

            failures.clear();
            one.armed = two.armed = true;
            String outcome;
            _Body? body;
            try {
              body = await run(
                cellar,
              ).boundedStep(const Duration(seconds: 10), '$name: $call ends');
              outcome = 'done';
            } on Object catch (error) {
              outcome = '${error.runtimeType}: $error';
            }
            one.armed = two.armed = false;
            final told = [...failures];
            final met = one.told + two.told > 0;
            if (body case (:final got, :final stored)) {
              expect(
                got,
                stored,
                reason: '$name: $call is done, with other bytes than stored',
              );
            }

            if (outcome.startsWith('CapabilityMissingError')) {
              expect(met, isFalse);
            } else if (outcome != 'done') {
              expect(
                outcome,
                'StateError: ${StateError('the store has been disposed')}',
              );
              // The parts that no object names may still be on their way out.
              bool isObject(String name) => !name.contains(' parts ');
              expect(
                before.difference(await held()).where(isObject),
                isEmpty,
                reason: 'gone',
              );
              // A read keeps the seals it opened, and no call more than those.
              expect(cipher.live, lessThanOrEqualTo(keysBefore + 1));
              expect(await cellar.read('k'), _long);
              expect(await cellar.exists('d'), isFalse);
            }
            // No lane, lock or pin is held: every kind of change goes through.
            for (final step in <Future<void> Function()>[
              () => cellar.write('k', _long),
              // No move: a part store leaves the parts of a moved object to its
              // sweep.
              () => cellar.copy('k', 'e'),
              () => cellar.delete('e'),
              () => cellar.write('d', _long),
              () => cellar.deletePrefix(''),
            ]) {
              await step().boundedStep(
                const Duration(seconds: 10),
                '$name: a change after $call',
              );
            }
            await close();
            expect(cipher.live, 0, reason: 'a key is kept');
            // Every object is deleted by now, so what is still there was left
            // by the call: a half-made body, a handle, the parts of no object.
            if (outcome.startsWith('StateError')) {
              expect(await held(), isEmpty, reason: 'left in the store');
            }
            // A pass that a timer starts tells of itself, whatever the call is.
            final heard = call == 'a pass' || call == 'shrinkTo';
            return (outcome: '$outcome${heard ? ' $told' : ''}', met: met);
          }

          final fromCall = await over(_Place.call);
          final fromStream = await over(_Place.stream);
          expect(fromStream, fromCall);
          if (!fromCall.met) markTestSkipped('it asks the store for no stream');
        }, timeout: t(40));
      }
    }
  });
}
