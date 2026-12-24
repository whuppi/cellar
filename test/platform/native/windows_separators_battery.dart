/// The one rule that puts a path in the form of Windows: every `/` is a `\`.
library;

import 'package:cellar/src/backends/file_system/os/platform/linux/linux_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/windows/windows_separators.dart';
import 'package:test/test.dart';

import '../../harness/timeouts.dart';

void registerWindowsSeparatorsTests() {
  group('windowsSeparators', () {
    const cases = {
      r'C:\a/b/c': r'C:\a\b\c',
      'C:/a/b': r'C:\a\b',
      '//server/share/x': r'\\server\share\x',
      r'C:\a\b': r'C:\a\b',
      'a/b': r'a\b',
      'name': 'name',
      '': '',
    };
    cases.forEach((input, expected) {
      test('"$input" is "$expected"', () {
        expect(windowsSeparators(input), expected);
      }, timeout: t(10));
    });

    test('a path of this system is left alone by systemPath on every system '
        'but Windows', () {
      expect(LinuxFileSystemOs().systemPath('/a/b'), '/a/b');
    }, timeout: t(10));
  });
}
