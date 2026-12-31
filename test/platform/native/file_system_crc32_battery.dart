/// The CRC-32 that this system's port offers: one value with the tables.
library;

import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/os/current_file_system_os.dart';
import 'package:cellar/src/foundation/crc32.dart';
import 'package:test/test.dart';

import '../../harness/timeouts.dart';

/// Registers the checks of this system's port.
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
  });
}
