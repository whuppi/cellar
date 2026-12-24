// vm-only: the real folder is a dart:io folder in the temp area of this machine.
/// Holds the folding fake to the folder the machine's temp area really is: the
/// same spelling, lookup and replacement, checked against both.
///
/// Whether the temp area folds case is probed, never assumed from the platform:
/// a group that finds the folder case-exact is skipped with that reason.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';

import '../../harness/volatile_file_system.dart';

/// Whether the temp folder of this machine folds case: a file written as `aA`
/// is found as `aa`.
bool _tempFolderFolds() {
  final probe = Directory.systemTemp.createTempSync('cellar-fold-probe-');
  try {
    File('${probe.path}/aA').writeAsBytesSync(const [1]);
    return File('${probe.path}/aa').existsSync();
  } finally {
    probe.deleteSync(recursive: true);
  }
}

/// Whether a rename over an entry of another case leaves the new spelling on
/// the temp folder of this machine (as NTFS does), or the entry's (as APFS
/// does). Probed on the folder, never assumed from the platform.
bool _renameKeepsHere() {
  final probe = Directory.systemTemp.createTempSync('cellar-keep-probe-');
  try {
    File('${probe.path}/aA').writeAsBytesSync(const [1]);
    File('${probe.path}/tmp').writeAsBytesSync(const [2]);
    File('${probe.path}/tmp').renameSync('${probe.path}/aa');
    return _realNames(probe.path).single == 'aa';
  } finally {
    probe.deleteSync(recursive: true);
  }
}

/// The names of the files and folders directly in [folder], as the disk spells
/// them, sorted.
List<String> _realNames(String folder) => [
  for (final entry in Directory(folder).listSync())
    entry.uri.pathSegments.where((s) => s.isNotEmpty).last,
]..sort();

/// The same listing on the fake, sorted.
Future<List<String>> _fakeNames(VolatileFileSystem disk, String folder) async {
  final names = [
    for (final entry
        in await disk.listFolder(folder, recursive: false).toList())
      entry.path.split('/').last,
  ]..sort();
  return names;
}

/// Registers the folding tests: the fake against the temp folder of this
/// machine, one sequence at a time.
void registerFoldingDiskTests() {
  final folds = _tempFolderFolds();
  final keeps = folds && _renameKeepsHere();
  group('the folding fake against the temp folder of this machine', () {
    late Directory root;
    setUp(() {
      root = Directory.systemTemp.createTempSync('cellar-folding-');
    });
    tearDown(() => root.deleteSync(recursive: true));

    test(
      'a write of aA then aa keeps one entry, spelled aA, on both',
      () async {
        final disk = VolatileFileSystem(foldsCase: true);
        await disk.createFolder('/store');
        await disk.writeFile('/store/aA', Uint8List.fromList([1]));
        await disk.writeFile('/store/aa', Uint8List.fromList([2]));
        File('${root.path}/aA').writeAsBytesSync(const [1]);
        File('${root.path}/aa').writeAsBytesSync(const [2]);
        expect(_realNames(root.path), await _fakeNames(disk, '/store'));
        expect(_realNames(root.path), ['aA']);
        expect(await disk.fileExists('/store/AA'), isTrue);
        expect(await disk.readFile('/store/aA'), [2]);
      },
    );

    test('a rename of aa over aA replaces the entry, spelled as this machine keeps it, on both', () async {
      final disk = VolatileFileSystem(foldsCase: true, renameKeeps: keeps);
      await disk.createFolder('/store');
      await disk.writeFile('/store/aA', Uint8List.fromList([1]));
      await disk.writeFile('/store/aa.tmp', Uint8List.fromList([2]));
      await disk.renameOver('/store/aa.tmp', '/store/aa');
      File('${root.path}/aA').writeAsBytesSync(const [1]);
      File('${root.path}/aa.tmp').writeAsBytesSync(const [2]);
      File('${root.path}/aa.tmp').renameSync('${root.path}/aa');
      expect(_realNames(root.path), await _fakeNames(disk, '/store'));
    });

    test('a file of a distinct name is not folded into another', () async {
      final disk = VolatileFileSystem(foldsCase: true);
      await disk.createFolder('/store');
      await disk.writeFile('/store/aA', Uint8List.fromList([1]));
      await disk.writeFile('/store/ab', Uint8List.fromList([2]));
      File('${root.path}/aA').writeAsBytesSync(const [1]);
      File('${root.path}/ab').writeAsBytesSync(const [2]);
      expect(_realNames(root.path), ['aA', 'ab']);
      expect(await _fakeNames(disk, '/store'), ['aA', 'ab']);
    });

    test('the default fake keeps every name exact', () async {
      final disk = VolatileFileSystem();
      await disk.createFolder('/store');
      await disk.writeFile('/store/aA', Uint8List.fromList([1]));
      await disk.writeFile('/store/aa', Uint8List.fromList([2]));
      expect(await _fakeNames(disk, '/store'), ['aA', 'aa']);
    });

    test(
      'a rename over an entry of another case keeps the spelling this machine '
      'keeps, on both',
      () async {
        final disk = VolatileFileSystem(foldsCase: true, renameKeeps: keeps);
        await disk.createFolder('/store');
        await disk.writeFile('/store/aA', Uint8List.fromList([1]));
        await disk.writeFile('/store/aa.tmp', Uint8List.fromList([2]));
        await disk.renameOver('/store/aa.tmp', '/store/aa');
        File('${root.path}/aA').writeAsBytesSync(const [1]);
        File('${root.path}/aa.tmp').writeAsBytesSync(const [2]);
        File('${root.path}/aa.tmp').renameSync('${root.path}/aa');
        expect(_realNames(root.path), await _fakeNames(disk, '/store'));
      },
    );

    test(
      'a rename to the entry\'s own other case spells the new name on both',
      () async {
        final disk = VolatileFileSystem(foldsCase: true, renameKeeps: keeps);
        await disk.createFolder('/store');
        await disk.writeFile('/store/aA', Uint8List.fromList([1]));
        await disk.renameOver('/store/aA', '/store/aa');
        File('${root.path}/aA').writeAsBytesSync(const [1]);
        File('${root.path}/aA').renameSync('${root.path}/aa');
        expect(_realNames(root.path), ['aa']);
        expect(await _fakeNames(disk, '/store'), ['aa']);
      },
    );

    test('a fake told to keep the new spelling spells the new name', () async {
      final disk = VolatileFileSystem(foldsCase: true, renameKeeps: true);
      await disk.createFolder('/store');
      await disk.writeFile('/store/aA', Uint8List.fromList([1]));
      await disk.writeFile('/store/aa.tmp', Uint8List.fromList([2]));
      await disk.renameOver('/store/aa.tmp', '/store/aa');
      expect(await _fakeNames(disk, '/store'), ['aa']);
    });
  }, skip: folds ? null : 'the temp folder of this machine is case-exact');
}
