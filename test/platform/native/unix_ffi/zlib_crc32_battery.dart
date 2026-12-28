/// The binding of zlib's `crc32` itself: null where the library cannot be used,
/// and no native memory left behind.
library;

import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/os/shared/unix/unix_zlib.dart';
import 'package:cellar/src/foundation/crc32.dart';
import 'package:test/test.dart';

import '../../../harness/timeouts.dart';

final String _zlib = switch (Platform.operatingSystem) {
  'linux' => 'libz.so.1',
  'android' => 'libz.so',
  _ => '/usr/lib/libz.1.dylib',
};

/// A library that every system of the kind has, and that has no `crc32`.
final String _libraryWithoutIt = switch (Platform.operatingSystem) {
  'linux' => 'libc.so.6',
  'android' => 'libc.so',
  _ => '/usr/lib/libobjc.A.dylib',
};

/// How much this process grew over 20,000 calls of [sum], each of which holds
/// 64 KiB of native memory while it runs: 1.2 GiB if none of it came back.
int _growthOver(void Function() sum) {
  for (var i = 0; i < 1000; i++) {
    sum();
  }
  final before = ProcessInfo.currentRss;
  for (var i = 0; i < 20000; i++) {
    sum();
  }
  return ProcessInfo.currentRss - before;
}

/// Registers the checks where the system has a zlib of its own.
void registerZlibCrc32Tests() {
  if (Platform.isWindows) return;
  group("zlib's crc32", () {
    test('is none when the library is not there, or has no such name', () {
      expect(zlibCrc32('libcellar_has_no_such_library.so'), isNull);
      expect(zlibCrc32(_libraryWithoutIt), isNull);
    });

    test('is none when it gives another value than the standard', () {
      expect(checkedCrc32((crc, bytes, length) => 0), isNull);
      expect(checkedCrc32(_byTables), isNotNull);
    });

    test('leaves no native memory behind, when it throws either', () {
      final bytes = Uint8List(64 * 1024)..fillRange(0, 64 * 1024, 5);
      final system = zlibCrc32(_zlib)!;
      expect(_growthOver(() => system(0, bytes)), lessThan(200 << 20));

      var broken = false;
      final failing = checkedCrc32(
        (crc, block, length) =>
            broken ? throw StateError('no sum') : _byTables(crc, block, length),
      )!;
      broken = true;
      expect(
        _growthOver(() => expect(() => failing(0, bytes), throwsStateError)),
        lessThan(200 << 20),
      );
    }, timeout: t(60));
  });
}

int _byTables(int crc, Pointer<Uint8> bytes, int length) {
  // Only for a sum from the start, which is all these tests ask of it.
  expect(crc, 0);
  return Crc32.of(bytes.asTypedList(length));
}
