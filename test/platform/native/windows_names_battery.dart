/// The name a Windows delete gives the file it renames away (plan A8, group 3).
/// The name logic is plain Dart and runs on every system: the Windows rows of
/// CI run this same file on Windows, and this Mac proves the logic here.
library;

import 'package:cellar/src/backends/file_system/os/platform/windows/windows_file_system_os.dart';
import 'package:test/test.dart';

import '../../harness/host_win32_calls.dart';

/// Windows' operating system with the clock frozen at one time.
final class _FrozenWindows extends WindowsFileSystemOs {
  _FrozenWindows(this._at) : super(calls: hostWin32Calls());

  final DateTime _at;

  @override
  DateTime now() => _at;
}

void registerWindowsNameTests() {
  group('the tombstone name of a Windows delete', () {
    test('two deletes of one file under one frozen clock name two '
        'tombstones', () {
      final os = _FrozenWindows(DateTime.utc(2026, 12, 16));
      // A crashed instance's tombstone stays where it was renamed to; the next
      // delete of the same file must not take its name.
      final crashed = os.tombstonePath('dir/k');
      final next = os.tombstonePath('dir/k');
      expect(next, isNot(crashed));
    });

    test(
      'a thousand tombstones of one file are distinct under a frozen clock',
      () {
        final os = _FrozenWindows(DateTime.utc(2026, 12, 16));
        final names = {
          for (var i = 0; i < 1000; i++) os.tombstonePath('dir/k'),
        };
        expect(names, hasLength(1000));
      },
    );
  });
}
