// How fast sealStream and openBody run, in MB/s (10^6 bytes): a measurement,
// not a law, so it is not a test and runs in no test lane.
//
// Run it with `make bench-seal`. It prints one table for each lane, each a
// release build: the VM, and Chrome from JavaScript and from WebAssembly. A
// row is where the source's lists come from, a column is the size of its
// events. 65,552 bytes is one sealed chunk.
//
// `dart test` compiles WebAssembly without optimization (-O0), which makes the
// SDK's copy of a list about three times slower than it is in an application.
// Never measure with it.
import 'dart:typed_data';

import 'package:cellar/src/decorators/encrypted/sealed/seal_frame.dart';
import 'package:cellar/src/decorators/encrypted/sealed/seal_stream.dart';
import 'package:cellar/src/foundation/chunk_buffer/chunk_buffer.dart';
import 'package:cellar_ciphers/cellar_ciphers.dart';

const _total = 4 * 1024 * 1024;
const _samples = 11;
const _sealSizes = [16384, 65536, 1048576];
const _openSizes = [16384, 65536, 65552, 1048576];

Future<int> _median(Future<void> Function() call) async {
  await call();
  final rates = <double>[];
  for (var sample = 0; sample < _samples; sample++) {
    final watch = Stopwatch()..start();
    await call();
    rates.add(_total / watch.elapsedMicroseconds);
  }
  rates.sort();
  return rates[_samples ~/ 2].round();
}

Stream<Uint8List> _events(Uint8List all, int size) => Stream.fromIterable([
  for (var at = 0; at < all.length; at += size)
    Uint8List.sublistView(
      all,
      at,
      at + size < all.length ? at + size : all.length,
    ),
]);

Uint8List _platformMade(Uint8List bytes) {
  final list = newChunkBuffer(bytes.length);
  fillChunkBuffer(list, 0, bytes, 0, bytes.length);
  return list;
}

Future<void> main() async {
  final key = await aes256Gcm.importKey(Uint8List(32));
  Stream<Uint8List> seal(Uint8List from, int size) => sealStream(
    _events(from, size),
    cipher: aes256Gcm,
    chunkKey: key,
    chunkExponent: 16,
  );
  final text = Uint8List(_total)..fillRange(0, _total, 0x5A);
  final body = BytesBuilder();
  await seal(text, _total).forEach(body.add);
  final sealed = Uint8List.fromList(body.takeBytes());
  final frame = sealFrame(storedLength: sealed.length, chunkExponent: 16)!;
  Stream<Uint8List> open(Uint8List from, int size) => openBody(
    _events(from, size),
    cipher: aes256Gcm,
    keyOf: (_) => key,
    lastKey: key,
    frame: frame,
  );

  // The first calls run before the code is warm, and no row should pay them.
  for (var i = 0; i < 20; i++) {
    await seal(text, 65536).drain<void>();
    await open(sealed, 65536).drain<void>();
  }
  print(
    '| Lists made by | ${[for (final size in _sealSizes) 'seal $size', for (final size in _openSizes) 'open $size'].join(' | ')} |',
  );
  for (final (name, plain, stored) in [
    ('Dart', text, sealed),
    ('the platform', _platformMade(text), _platformMade(sealed)),
  ]) {
    final cells = [
      for (final size in _sealSizes)
        await _median(() => seal(plain, size).drain<void>()),
      for (final size in _openSizes)
        await _median(() => open(stored, size).drain<void>()),
    ];
    print('| $name | ${cells.join(' | ')} |');
  }
  print('done');
}
