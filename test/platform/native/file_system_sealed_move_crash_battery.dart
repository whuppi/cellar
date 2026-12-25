/// A power cut at every step of the move of a sealed object over another one:
/// the record holds the only copy of a data key, so no state may lose one.
library;

import 'dart:typed_data';

import 'package:cellar/backend.dart' show EncryptedBackend, Durability;
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:test/test.dart';

import '../../batteries/sealed_transfers_battery.dart' show sealedBox;
import '../../harness/timeouts.dart';
import '../../harness/volatile_file_system.dart';

const _root = '/store';

Uint8List _bytes(int length, int seed) =>
    Uint8List.fromList([for (var i = 0; i < length; i++) (i * 7 + seed) % 251]);

void registerFileSystemSealedMoveCrashTests() {
  // The two bodies have one length, so a record of one could pass for the
  // other's by its size.
  final moved = _bytes(5000, 1);
  final replaced = _bytes(5000, 2);

  Future<T> withBox<T>(
    VolatileFileSystem disk,
    Durability level,
    Future<T> Function(EncryptedBackend box) body,
  ) async {
    final files = fileSystemBackendWithSeams(
      _root,
      os: disk,
      durability: level,
    );
    final box = sealedBox(files);
    try {
      return await body(box);
    } finally {
      await box.dispose();
      try {
        await files.dispose();
      } on SimulatedCrash {
        // The disk is gone with the process.
      }
    }
  }

  for (final model in FlushModel.values) {
    for (final level in Durability.values) {
      test('no power cut in a move over a sealed object loses one: '
          '${model.name}, ${level.name}', () async {
        final base = VolatileFileSystem(flushModel: model);
        await withBox(base, Durability.strict, (box) async {
          await box.write('a', moved);
          await box.write('b', replaced);
        });
        var states = 0;
        var landed = false;
        for (var step = 1; !landed; step++) {
          expect(step, lessThan(200));
          final disk = base.crashStates().last;
          landed = await withBox(disk, level, (box) async {
            await box.exists('a');
            disk.failAt(step);
            try {
              await box.capabilities.mover!.move('a', 'b');
              return true;
            } on SimulatedCrash {
              return false;
            }
          });
          for (final state in disk.crashStates()) {
            states++;
            await withBox(state, level, (box) async {
              final where = 'step $step, state $states';
              final source = await box.exists('a') ? await box.read('a') : null;
              final dest = await box.exists('b') ? await box.read('b') : null;
              expect(source, anyOf(isNull, moved), reason: where);
              expect(dest, anyOf(isNull, moved, replaced), reason: where);
              if (source == null) expect(dest, moved, reason: where);
            });
          }
        }
        expect(states, greaterThan(5));
      }, timeout: t(60));
    }
  }
}
