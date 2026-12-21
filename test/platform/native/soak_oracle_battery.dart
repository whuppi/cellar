// vm-only: a forced write between the soak sampler's head and read.
import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/file_system_backend_native.dart';
import 'package:test/test.dart';

import '../../harness/soak.dart';
import '../../harness/timeouts.dart';
import '../../harness/volatile_file_system.dart';

final DateTime _fixed = DateTime.utc(2030, 1, 1);

Uint8List _filled(int length, int value) =>
    Uint8List(length)..fillRange(0, length, value);

/// A disk whose clock is frozen, so the two bodies below share a time, and
/// which lands the second write when the sampler reads the body.
final class _TieWriteDisk extends VolatileFileSystem {
  _TieWriteDisk() : super(now: () => _fixed);

  late FileSystemBackend writer;
  Uint8List? nextBody;

  @override
  Future<Uint8List> readFile(String path) async {
    final next = nextBody;
    if (next != null && path == '/s/soak/k0') {
      nextBody = null;
      await writer.write('soak/k0', next);
    }
    return super.readFile(path);
  }
}

void registerSoakOracleTests() {
  group('soak oracle', () {
    test('a write with the same modification time but another etag is skipped '
        'as changed', () async {
      final disk = _TieWriteDisk();
      final writer = fileSystemBackendWithSeams('/s', os: disk);
      final reader = fileSystemBackendWithSeams('/s', os: disk);
      addTearDown(reader.dispose);
      addTearDown(writer.dispose);
      disk.writer = writer;

      await writer.write('soak/k0', _filled(267, 65));
      disk.nextBody = _filled(180, 66);

      final look = await sampleSoak(reader);
      expect(look.problems, isEmpty);
      expect(look.checked, 0);
    }, timeout: t(10));
  });
}
