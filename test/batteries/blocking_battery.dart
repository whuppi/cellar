/// How long one call of a cellar holds the isolate that makes it, and the law
/// that this time does not grow with the data.
///
/// The law needs no number for a machine: work that pauses holds the isolate as
/// long for a store many times larger, and work that does not holds it that many
/// times longer. The smaller body is less than one part of a store, so the work
/// on a whole part is seen too. Every measurement prints one line,
/// `freeze: <scenario> <size> min <ms> max <ms>`, so the true times of each
/// machine are in its log.
library;

import 'dart:typed_data';

import 'package:cellar/cellar.dart';
import 'package:test/test.dart';

import '../harness/longest_block.dart';
import '../harness/part_stacks.dart';
import '../harness/test_encryption.dart';
import '../harness/test_seal_ciphers.dart';
import '../harness/timeouts.dart';
import '../harness/turning_part_store.dart';

const int _mebibyte = 1024 * 1024;

/// The two bodies of the scenarios that count bytes.
const int _smallBody = 64 * 1024;
const int _largeBody = 16 * _mebibyte;

/// The two stores of the scenarios that count objects.
const (int, int) _stores = (512, 8192);

/// Two blocks under this time are both short, whatever their ratio.
const Duration _floor = Duration(milliseconds: 4);

/// A bucket that keeps a checksum with every object and checks it at every
/// read, which a store built for this battery has to do.
const BucketConfig blockingBucket = BucketConfig(
  checksum: true,
  verifyReads: true,
);

/// Builds a cellar that is not open yet: each call answers another cellar over
/// the same store. The cellars and the store end with the test.
typedef BlockingStore = Cellar Function({CellarEncryption? encryption});

/// Registers every scenario over the stores that [create] makes, one for each
/// test.
void runBlockingBattery(String label, Future<BlockingStore> Function() create) {
  Future<Cellar> opened({required bool encrypted}) async {
    final store = await create();
    final cellar = store(
      encryption: encrypted
          ? testEncryption(cipher: quickCipher, chunkSize: 64 * 1024)
          : null,
    );
    await cellar.open();
    return cellar;
  }

  group('a call holds the isolate no longer for more data, over $label', () {
    for (final encrypted in [false, true]) {
      final kind = encrypted ? 'encrypted ' : '';
      final runs = encrypted ? 5 : 9;

      test('${kind}write of a buffer', () async {
        final cellar = await opened(encrypted: encrypted);
        await holdBytesLaw('$label, ${kind}write', runs, (size) async {
          final bytes = _bytes(size);
          return () => cellar.write('a', bytes);
        });
      }, timeout: t(60));

      test('${kind}read of a buffer', () async {
        final cellar = await opened(encrypted: encrypted);
        await holdBytesLaw('$label, ${kind}read', runs, (size) async {
          await cellar.write('a', _bytes(size));
          return () => cellar.read('a');
        });
      }, timeout: t(60));

      test('${kind}writeStream of one chunk', () async {
        final cellar = await opened(encrypted: encrypted);
        await holdBytesLaw('$label, ${kind}writeStream', runs, (size) async {
          final bytes = _bytes(size);
          return () => cellar.writeStream('a', Stream.value(bytes));
        });
      }, timeout: t(60));
    }

    test('open of a store with many objects', () async {
      final store = await create();
      await holdObjectsLaw('$label, open', 9, (count) async {
        await _fill(store, count);
        return () => store().open();
      });
    }, timeout: t(60));

    test('list of many keys', () async {
      final store = await create();
      await holdObjectsLaw('$label, list', 9, (count) async {
        await _fill(store, count);
        final cellar = store();
        await cellar.open();
        expect(await cellar.list(''), hasLength(count));
        return () => cellar.list('');
      });
    }, timeout: t(60));
  });
}

/// The scenarios over the part store engine.
void runPartStoreBlockingBattery() =>
    runBlockingBattery('PartStoreBackend', partStoreOfTurns);

/// A part store with parts of 1 MiB, whose every answer takes a turn.
Future<BlockingStore> partStoreOfTurns() async {
  final parts = TurningPartStore(maxValueBytes: _mebibyte);
  return ({CellarEncryption? encryption}) {
    final backend = partStoreBackend(
      store: parts,
      partSize: _mebibyte,
      checksum: true,
      verifyReads: true,
    );
    final cellar = Cellar.withBackends(
      {'main': backend},
      defaultBucket: 'main',
      encryption: encryption,
    );
    addTearDown(() async {
      await cellar.dispose();
      await backend.dispose();
    });
    return cellar;
  };
}

Uint8List _bytes(int size) {
  final bytes = Uint8List(size);
  for (var i = 0; i < size; i++) {
    bytes[i] = i * 7 + 3;
  }
  return bytes;
}

/// Writes objects until [store] holds [count].
Future<void> _fill(BlockingStore store, int count) async {
  final cellar = store();
  await cellar.open();
  final held = (await cellar.listKeys('')).length;
  const atOnce = 32;
  for (var i = held; i < count; i += atOnce) {
    await Future.wait([
      for (var j = i; j < count && j < i + atOnce; j++)
        cellar.write('folder/${'$j'.padLeft(6, '0')}', _bytes(1)),
    ]);
  }
  await cellar.dispose();
}

/// Brings the store to one size and answers the call to measure.
typedef PrepareSize = Future<Future<void> Function()> Function(int size);

/// The law over a body of 64 KiB and one of [large] bytes. [before] brings the
/// store back to the size before each call, for a call that can be made only
/// once.
Future<void> holdBytesLaw(
  String scenario,
  int runs,
  PrepareSize prepare, {
  int large = _largeBody,
  Future<void> Function(int size)? before,
}) => _law(
  scenario,
  runs,
  (_smallBody, large),
  (size) => '${size ~/ 1024} KiB',
  prepare,
  before,
);

/// The law over two [stores] of so many objects. [before] is as in
/// [holdBytesLaw].
Future<void> holdObjectsLaw(
  String scenario,
  int runs,
  PrepareSize prepare, {
  (int, int) stores = _stores,
  Future<void> Function(int count)? before,
}) =>
    _law(scenario, runs, stores, (count) => '$count objects', prepare, before);

Future<void> _law(
  String scenario,
  int runs,
  (int, int) sizes,
  String Function(int size) named,
  PrepareSize prepare,
  Future<void> Function(int size)? before,
) async {
  Future<Duration> measured(int size) async {
    final spread = await blockSpread(
      await prepare(size),
      runs: runs,
      before: before == null ? null : () => before(size),
    );
    print(
      'freeze: $scenario ${named(size)} '
      'min ${_ms(spread.min)} max ${_ms(spread.max)}',
    );
    return spread.min;
  }

  final (small, large) = sizes;
  final few = await measured(small);
  final many = await measured(large);
  final most = few * 2 > _floor ? few * 2 : _floor;
  expect(
    many,
    lessThanOrEqualTo(most),
    reason:
        '${named(large)} held the isolate for ${_ms(many)} ms and '
        '${named(small)} for ${_ms(few)} ms, so work of this call does not '
        'pause',
  );
}

String _ms(Duration time) => (time.inMicroseconds / 1000).toStringAsFixed(2);
