/// The CRC-32 of the system's own library: one value with the tables, null
/// where it cannot be used, and no native memory left behind.
library;

import 'dart:ffi';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/os/current_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/shared/unix/unix_zlib.dart';
import 'package:cellar/src/foundation/crc32.dart';
import 'package:test/test.dart';

import '../../harness/timeouts.dart';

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

/// Registers the checks of this system's port and of the call behind it.
void registerFileSystemCrc32Tests() {
  group("the system's CRC-32", () {
    if (Platform.isWindows) {
      test('is none on Windows', () {
        expect(currentFileSystemOs().systemCrc32, isNull);
      });
      return;
    }

    test('gives the value of the tables, for any length, offset and cut', () {
      final system = currentFileSystemOs().systemCrc32;
      expect(system, isNotNull);
      final random = Random(7);
      final all = Uint8List(600 * 1024);
      for (var i = 0; i < all.length; i++) {
        all[i] = random.nextInt(256);
      }
      for (var round = 0; round < 300; round++) {
        final from = random.nextInt(64);
        final length = round.isEven
            ? random.nextInt(200)
            : random.nextInt(all.length - from);
        final bytes = Uint8List.sublistView(all, from, from + length);
        final crc = Crc32(system);
        for (var at = 0; at < length;) {
          final end = min(length, at + 1 + random.nextInt(200 * 1024));
          crc.add(Uint8List.sublistView(bytes, at, end));
          at = end;
        }
        expect(crc.value, Crc32.of(bytes), reason: '$length bytes at $from');
      }
      for (final length in [0, 1, 65535, 65536, 65537, 131072]) {
        final bytes = Uint8List.sublistView(all, 0, length);
        expect(
          (Crc32(system)..add(bytes)).value,
          Crc32.of(bytes),
          reason: '$length bytes',
        );
      }
    }, timeout: t(30));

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
      final system = currentFileSystemOs().systemCrc32!;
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
