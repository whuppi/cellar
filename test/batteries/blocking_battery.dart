/// How long one call of a cellar holds the isolate that makes it, and the law
/// that this time does not grow with the data.
///
/// The law needs no number for a machine: work that pauses holds the isolate as
/// long for sixteen times the data, and work that does not holds it sixteen
/// times longer. Every measurement prints one line,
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

/// The smaller store of the scenarios that count objects.
const int _objects = 512;

/// The larger size of a scenario is this many times the smaller one.
const int _growth = 16;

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
          ? testEncryption(cipher: testOwnCipher, chunkSize: 64 * 1024)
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
        await _lawByBytes('$label, ${kind}write', runs, (size) async {
          final bytes = _bytes(size);
          return () => cellar.write('a', bytes);
        });
      }, timeout: t(60));

      test('${kind}read of a buffer', () async {
        final cellar = await opened(encrypted: encrypted);
        await _lawByBytes('$label, ${kind}read', runs, (size) async {
          await cellar.write('a', _bytes(size));
          return () => cellar.read('a');
        });
      }, timeout: t(60));

      test('${kind}writeStream of one chunk', () async {
        final cellar = await opened(encrypted: encrypted);
        await _lawByBytes('$label, ${kind}writeStream', runs, (size) async {
          final bytes = _bytes(size);
          return () => cellar.writeStream('a', Stream.value(bytes));
        });
      }, timeout: t(60));
    }

    test('open of a store with many objects', () async {
      final store = await create();
      await _lawByObjects('$label, open', (count) async {
        await _fill(store, count);
        return () => store().open();
      });
    }, timeout: t(60));

    test('list of many keys', () async {
      final store = await create();
      await _lawByObjects('$label, list', (count) async {
        await _fill(store, count);
        final cellar = store();
        await cellar.open();
        expect(await cellar.list(''), hasLength(count));
        return () => cellar.list('');
      });
    }, timeout: t(60));
  });
}

/// The scenarios over the part store engine, with parts of 1 MiB.
void runPartStoreBlockingBattery() {
  runBlockingBattery('PartStoreBackend', () async {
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
  });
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
typedef _Prepare = Future<Future<void> Function()> Function(int size);

/// The law over a buffer of 1 MiB and one of 16.
Future<void> _lawByBytes(String scenario, int runs, _Prepare prepare) => _law(
  scenario,
  runs,
  _mebibyte,
  (size) => '${size ~/ _mebibyte} MiB',
  prepare,
);

/// The law over a store of [_objects] objects and one of sixteen times as many.
Future<void> _lawByObjects(String scenario, _Prepare prepare) =>
    _law(scenario, 9, _objects, (count) => '$count objects', prepare);

Future<void> _law(
  String scenario,
  int runs,
  int small,
  String Function(int size) named,
  _Prepare prepare,
) async {
  Future<Duration> measured(int size) async {
    final spread = await blockSpread(await prepare(size), runs: runs);
    print(
      'freeze: $scenario ${named(size)} '
      'min ${_ms(spread.min)} max ${_ms(spread.max)}',
    );
    return spread.min;
  }

  final few = await measured(small);
  final many = await measured(small * _growth);
  final most = few * 2 > _floor ? few * 2 : _floor;
  expect(
    many,
    lessThanOrEqualTo(most),
    reason:
        '$_growth times the data held the isolate for ${_ms(many)} ms and the '
        'smaller size for ${_ms(few)} ms, so work of this call does not pause',
  );
}

String _ms(Duration time) => (time.inMicroseconds / 1000).toStringAsFixed(2);
