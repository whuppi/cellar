/// The path the Windows API is given: a short one as it is, a longer one in the
/// `\\?\` form, which lifts the 260-character limit and resolves nothing.
library;

import 'package:cellar/src/backends/file_system/os/platform/windows/windows_file_system_os.dart';
import 'package:test/test.dart';

void registerWindowsApiPathTests() {
  group('the path given to the Windows API', () {
    final long = 'n' * 245;

    test('a short path is given as it is, whatever it holds', () {
      for (final path in [
        r'C:\store\a',
        'C:/store/a',
        r'C:\app\..\data\\x',
        r'\\server\share\x',
        'store/a',
        'C:/${'n' * 244}',
      ]) {
        expect(winApiPath(path), path);
      }
    });

    test(
      'a long drive path takes the form, its separators and dots resolved',
      () {
        expect(winApiPath('C:\\s\\$long\\a'), '\\\\?\\C:\\s\\$long\\a');
        expect(winApiPath('C:/s/$long/a'), '\\\\?\\C:\\s\\$long\\a');
        expect(winApiPath('C:/app/../s/./$long//a/'), '\\\\?\\C:\\s\\$long\\a');
        expect(winApiPath('C:/../../$long/abcde'), '\\\\?\\C:\\$long\\abcde');
      },
    );

    test('a long UNC path takes the UNC form and never loses its share', () {
      expect(
        winApiPath('//server/share/../../$long/x'),
        '\\\\?\\UNC\\server\\share\\$long\\x',
      );
    });

    test('a long path that has a form already, or is relative, is kept', () {
      expect(winApiPath('\\\\?\\C:\\$long\\a'), '\\\\?\\C:\\$long\\a');
      expect(winApiPath('\\\\.\\C:\\$long\\a'), '\\\\.\\C:\\$long\\a');
      expect(winApiPath('store/$long/a'), 'store\\$long\\a');
    });
  });
}
