/// The volatile filesystem's own rules: what is visible, what a flush
/// makes durable, which disk states a crash may leave, and where a crash
/// point stops the work.
library;

import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:test/test.dart';

import '../../harness/kill_points.dart' show differentDisks;
import '../../harness/step_log.dart';
import '../../harness/volatile_file_system.dart';

Uint8List bytes(String text) => Uint8List.fromList(text.codeUnits);

/// Every visible file of [fs] with its content.
Future<Map<String, String>> files(VolatileFileSystem fs) async {
  final out = <String, String>{};
  await for (final e in fs.listFolder('/', recursive: true)) {
    if (e.isFile) out[e.path] = String.fromCharCodes(await fs.readFile(e.path));
  }
  return out;
}

/// A disk whose folder `/d` is durable and empty.
Future<VolatileFileSystem> diskWithFolder() async {
  final fs = VolatileFileSystem();
  await fs.createFolder('/d');
  await fs.flushFolder('/');
  return fs;
}

/// Writes [text] to [path] and flushes the file: its data is durable, its
/// name still as pending as the call left it.
Future<void> writeDurable(
  VolatileFileSystem fs,
  String path,
  String text,
) async {
  await fs.writeFile(path, bytes(text));
  await fs.flushFile(path);
}

/// A disk's files as one comparable line, names in order.
String show(Map<String, String> disk) =>
    [for (final name in disk.keys.toList()..sort()) '$name=${disk[name]}']
        .join(' ');

Future<Set<String>> describe(List<VolatileFileSystem> states) async => {
  for (final state in states) show(await files(state)),
};

void registerVolatileFileSystemTests() {
  group('a loop on the volatile file system', () {
    test('reaches a timer of its own, so a bound names it', () async {
      final disk = VolatileFileSystem();
      var stop = false;
      Future<void> spin() async {
        while (!stop) {
          await disk.fileExists('x');
        }
      }

      await expectLater(
        spin().boundedStep(
          const Duration(milliseconds: 200),
          'a bound names the spinning loop',
        ),
        throwsA(isA<TestFailure>()),
      );
      stop = true;
    });
  });

  group('what every call sees', () {
    test('pending work is visible at once', () async {
      final fs = await diskWithFolder();
      final w = await fs.openWrite('/d/a');
      await w.add(bytes('abc'));
      await w.close();
      expect(await fs.fileExists('/d/a'), isTrue);
      expect(String.fromCharCodes(await fs.readFile('/d/a')), 'abc');
      expect((await fs.statFile('/d/a'))!.size, 3);
      expect(await fs.folderExists('/d'), isTrue);
      expect(await fs.fileExists('/d'), isFalse);
      expect(await fs.statFile('/d'), isNull);
    });

    test(
      'createFolder is recursive and a no-op when the folder exists',
      () async {
        final fs = VolatileFileSystem();
        await fs.createFolder('/a/b/c');
        await fs.createFolder('/a/b/c');
        expect(await fs.folderExists('/a/b/c'), isTrue);
        final states = fs.crashStates();
        expect(states, hasLength(8));
        var whole = 0;
        for (final state in states) {
          if (await state.folderExists('/a/b/c')) whole++;
        }
        expect(whole, 1);
      },
    );

    test('a file in a missing folder is refused like the real call', () async {
      final fs = VolatileFileSystem();
      expect(
        fs.writeFile('/nope/a', bytes('x')),
        throwsA(isA<FileSystemException>()),
      );
      expect(fs.openWrite('/nope/a'), throwsA(isA<FileSystemException>()));
    });

    test('reading a missing file and renaming a missing source throw '
        'FileSystemException; listing a missing folder is empty', () async {
      final fs = await diskWithFolder();
      expect(fs.readFile('/d/x'), throwsA(isA<FileSystemException>()));
      expect(
        fs.renameOver('/d/x', '/d/y'),
        throwsA(isA<FileSystemException>()),
      );
      expect(await fs.listFolder('/nope', recursive: false).toList(), isEmpty);
      expect(
        fs.readFileRange('/d/x', start: 0, length: 1),
        throwsA(isA<FileSystemException>()),
      );
    });

    test('deleteFile on an absent file does nothing; deleteFolder refuses a '
        'full folder unless recursive', () async {
      final fs = await diskWithFolder();
      await fs.deleteFile('/d/absent');
      await fs.writeFile('/d/a', bytes('x'));
      expect(
        fs.deleteFolder('/d', recursive: false),
        throwsA(isA<FileSystemException>()),
      );
      await fs.deleteFolder('/d', recursive: true);
      expect(await fs.folderExists('/d'), isFalse);
    });

    test('readFileRange clips at the end of the file', () async {
      final fs = await diskWithFolder();
      await fs.writeFile('/d/a', bytes('abcdef'));
      Future<String> range(int start, int length) async => String.fromCharCodes(
        await fs.readFileRange('/d/a', start: start, length: length),
      );
      expect(await range(2, 2), 'cd');
      expect(await range(4, 100), 'ef');
      expect(await range(9, 3), '');
    });

    test('listFolder reports files and folders, flat or recursive', () async {
      final fs = await diskWithFolder();
      await fs.createFolder('/d/sub');
      await fs.writeFile('/d/a', bytes('x'));
      await fs.writeFile('/d/sub/b', bytes('y'));
      final flat = await fs.listFolder('/d', recursive: false).toList();
      expect(
        {for (final e in flat) e.path: e.isFile},
        {'/d/a': true, '/d/sub': false},
      );
      final deep = await fs.listFolder('/d', recursive: true).toList();
      expect(
        {for (final e in deep) e.path: e.isFile},
        {'/d/a': true, '/d/sub': false, '/d/sub/b': true},
      );
    });

    test('openRead and createTempFolder', () async {
      final fs = await diskWithFolder();
      await fs.writeFile('/d/a', bytes('hey'));
      final chunks = await fs.openRead('/d/a').toList();
      expect(String.fromCharCodes(chunks.expand((c) => c).toList()), 'hey');
      final one = await fs.createTempFolder('p_');
      final two = await fs.createTempFolder('p_');
      expect(one, isNot(two));
      expect(await fs.folderExists(one), isTrue);
    });

    test('modification times come from the injected clock', () async {
      var tick = 0;
      final fs = VolatileFileSystem(
        now: () => DateTime.fromMillisecondsSinceEpoch(tick += 10, isUtc: true),
      );
      await fs.writeFile('/a', bytes('1'));
      final first = (await fs.statFile('/a'))!.modified;
      await fs.writeFile('/a', bytes('2'));
      final second = (await fs.statFile('/a'))!.modified;
      expect(second.difference(first), const Duration(milliseconds: 10));
    });

    test('the default clock advances one millisecond per call', () async {
      final fs = VolatileFileSystem();
      await fs.writeFile('/a', bytes('1'));
      await fs.writeFile('/b', bytes('1'));
      final a = (await fs.statFile('/a'))!.modified;
      final b = (await fs.statFile('/b'))!.modified;
      expect(b.difference(a), const Duration(milliseconds: 1));
    });
  });

  group('crash states of a file written through a stream and renamed', () {
    late VolatileFileSystem fs;
    late List<VolatileFileSystem> states;

    setUp(() async {
      fs = await diskWithFolder();
      await writeDurable(fs, '/d/old', 'AAAA');
      await fs.flushFolder('/d');
      final w = await fs.openWrite('/d/tmp');
      await w.add(bytes('BBBBBBBB'));
      await w.close();
      await fs.flushFolder('/d');
      await fs.renameOver('/d/tmp', '/d/new');
      states = fs.crashStates();
    });

    test('a state has the new name with empty data', () async {
      expect(
        await describe(states),
        contains(show({'/d/old': 'AAAA', '/d/new': ''})),
      );
    });

    test('a state has the new name with half the data', () async {
      expect(
        await describe(states),
        contains(show({'/d/old': 'AAAA', '/d/new': 'BBBB'})),
      );
    });

    test('a state has the new name with all the data', () async {
      expect(
        await describe(states),
        contains(show({'/d/old': 'AAAA', '/d/new': 'BBBBBBBB'})),
      );
    });

    test('a state still has the old name of the rename', () async {
      expect(
        await describe(states),
        contains(show({'/d/old': 'AAAA', '/d/tmp': ''})),
      );
      expect(
        await describe(states),
        contains(show({'/d/old': 'AAAA', '/d/tmp': 'BBBB'})),
      );
    });

    test('a rename inside a folder is never half-applied', () async {
      for (final state in states) {
        final names = (await files(state)).keys.toSet();
        expect(
          names.contains('/d/tmp') != names.contains('/d/new'),
          isTrue,
          reason: 'exactly one of the two names exists in $names',
        );
      }
      // Two names; the temp's bytes, unflushed, have four choices: what the
      // disk held before (empty), the first half, the whole, and the zero-filled
      // length, which exists because no flush ordered those bytes.
      expect(states, hasLength(2 * 4));
    });
  });

  group('each different disk once', () {
    /// All that the calls of the port answer about [fs], from the root down.
    Future<String> told(VolatileFileSystem fs) async {
      final out = <String>[];
      Future<void> look(String folder) async {
        out.add('$folder/ ${await fs.statFolder(folder)}');
        final entries = await fs.listFolder(folder, recursive: false).toList();
        for (final entry in entries) {
          if (!entry.isFile) {
            await look(entry.path);
            continue;
          }
          final facts = (await fs.statFile(entry.path))!;
          out.add(
            '${entry.path} ${facts.size} ${facts.modified} '
            '${await fs.readFile(entry.path)}',
          );
        }
      }

      await look('/d');
      return out.join('\n');
    }

    test('the removal of a tree leaves few disks many times over, and none is '
        'left out', () async {
      final fs = await diskWithFolder();
      await fs.createFolder('/d/t');
      for (final name in ['a', 'b', 'c', 'd']) {
        await fs.writeFile('/d/t/$name', bytes(name));
      }
      fs.settle();
      await fs.deleteFolder('/d/t', recursive: true);

      final states = fs.crashStates();
      final kept = differentDisks(states).toList();

      // Five names, so 32 states: any subset of the four files while the
      // folder stands, and one disk without the folder.
      expect(states, hasLength(32));
      expect(kept, hasLength(17));
      final all = {for (final state in states) await told(state)};
      expect({for (final state in kept) await told(state)}, all);
      expect(all, hasLength(17));
      expect([
        for (final state in fs.differentCrashStates()) state.image,
      ], unorderedEquals([for (final state in kept) state.image]));
    });

    for (final model in FlushModel.values) {
      test('are all the disks of the crash states, over random calls, '
          '${model.name}', () async {
        var states = 0;
        var different = 0;
        for (var seed = 0; seed < 60; seed++) {
          final random = Random(seed);
          final fs = VolatileFileSystem(flushModel: model);
          const folders = ['/d', '/d/t', '/d/t/u', '/e'];
          for (final folder in ['/d', '/e']) {
            await fs.createFolder(folder);
          }
          await fs.writeFile('/d/a', bytes('old'));
          fs.settle();
          String folder() => folders[random.nextInt(folders.length)];
          String file() => '${folder()}/${'abc'[random.nextInt(3)]}';
          for (var step = 0; step < 7; step++) {
            try {
              switch (random.nextInt(9)) {
                case 0 || 1:
                  await fs.createFolder(folder());
                case 2 || 3:
                  await fs.writeFile(file(), bytes('step $step'));
                case 4:
                  await fs.renameOver(file(), file());
                case 5:
                  await fs.renameFolder(folder(), folder());
                case 6:
                  await fs.deleteFolder(folder(), recursive: true);
                case 7:
                  await fs.hardLink(file(), file());
                case 8:
                  await fs.flushFolder(folder());
              }
            } on FileSystemException {
              // A call the disk refuses changes nothing.
            }
          }
          final all = fs.crashStates();
          final once = fs.differentCrashStates();
          states += all.length;
          different += once.length;
          final images = [for (final state in once) state.image];
          expect(images.toSet(), hasLength(images.length), reason: '$seed');
          expect(images.toSet(), {
            for (final state in all) state.image,
          }, reason: 'seed $seed');
        }
        expect(different, lessThan(states));
        expect(different, greaterThan(200));
      });
    }

    test('two disks that differ in one thing a call can see are two', () async {
      Future<VolatileFileSystem> disk({
        String text = 'text',
        int second = 0,
        List<String> order = const ['x', 'y'],
        bool oneFile = false,
        bool extraFolder = false,
        bool secondDevice = false,
      }) async {
        final fs = VolatileFileSystem(now: () => DateTime.utc(2026));
        await fs.createFolder('/d');
        if (secondDevice) await fs.mount('/d/m');
        if (extraFolder) await fs.createFolder('/d/m');
        for (final name in order) {
          await fs.writeFile('/d/$name', bytes(text));
        }
        await fs.setModified('/d/x', DateTime.utc(2026, 1, 1, 0, 0, second));
        await fs.hardLink('/d/x', '/d/z');
        if (!oneFile) {
          await fs.deleteFile('/d/z');
          await fs.writeFile('/d/z', bytes(text));
          await fs.setModified('/d/z', DateTime.utc(2026, 1, 1, 0, 0, second));
        }
        fs.settle();
        return fs;
      }

      expect(differentDisks([await disk(), await disk()]), hasLength(1));
      expect(
        differentDisks([
          await disk(),
          await disk(text: 'tex_'),
          await disk(second: 1),
          await disk(order: ['y', 'x']),
          await disk(oneFile: true),
          await disk(extraFolder: true),
          await disk(secondDevice: true),
        ]),
        hasLength(7),
      );
    });
  });

  group('crash states and flushes', () {
    test('writeFile leaves its data pending: a state may keep the name '
        'with none, half or all of it', () async {
      final fs = await diskWithFolder();
      await fs.writeFile('/d/a', bytes('data'));
      final contents = {
        for (final state in fs.crashStates()) (await files(state))['/d/a'],
      };
      // The fourth choice is the zero-filled length: no flush ordered the bytes.
      expect(contents, {null, '', 'da', 'data', '\u0000' * 4});
    });

    test('writeFile data survives in every state where its name does, '
        'once flushed', () async {
      final fs = await diskWithFolder();
      await writeDurable(fs, '/d/a', 'data');
      final seen = <bool>{};
      for (final state in fs.crashStates()) {
        final disk = await files(state);
        seen.add(disk.containsKey('/d/a'));
        if (disk.containsKey('/d/a')) expect(disk['/d/a'], 'data');
      }
      expect(seen, {true, false});
    });

    test(
      'copyFile onto an existing file changes its data in place, pending',
      () async {
        final fs = await diskWithFolder();
        await writeDurable(fs, '/d/dest', 'OLD');
        await fs.flushFolder('/d');
        await writeDurable(fs, '/d/src', 'NEWNEW');
        await fs.flushFolder('/d');
        await fs.copyFile('/d/src', '/d/dest');
        expect((await files(fs))['/d/dest'], 'NEWNEW');
        expect((await files(fs.afterKill()))['/d/dest'], 'NEWNEW');
        final contents = {
          for (final state in fs.crashStates()) (await files(state))['/d/dest'],
        };
        // The zero-filled length of the new data: no flush ordered its bytes.
        expect(contents, {'OLD', 'NEWNEW', 'NEW', '\u0000' * 6});
      },
    );

    test('copyFile to a new name leaves the data pending', () async {
      final fs = await diskWithFolder();
      await writeDurable(fs, '/d/src', 'NEWNEW');
      await fs.flushFolder('/d');
      await fs.copyFile('/d/src', '/d/dest');
      final contents = {
        for (final state in fs.crashStates()) (await files(state))['/d/dest'],
      };
      // The zero-filled length of the new data: no flush ordered its bytes.
      expect(contents, {null, '', 'NEW', 'NEWNEW', '\u0000' * 6});
    });

    test('openWrite on an existing file truncates it at once, and a crash '
        'may keep the old data', () async {
      final fs = await diskWithFolder();
      await writeDurable(fs, '/d/a', 'OLDOLD');
      await fs.flushFolder('/d');
      final w = await fs.openWrite('/d/a');
      expect((await files(fs))['/d/a'], '');
      await w.add(bytes('ZZ'));
      await w.close();
      final contents = {
        for (final state in fs.crashStates()) (await files(state))['/d/a'],
      };
      // The zero-filled length of the new data: no flush ordered its bytes.
      expect(contents, {'OLDOLD', 'ZZ', 'Z', '\u0000' * 2});
    });

    group('writeFile and copyFile are two mutations', () {
      Future<VolatileFileSystem> diskWithOld() async {
        final fs = await diskWithFolder();
        await writeDurable(fs, '/d/dest', 'OLDOLD');
        await writeDurable(fs, '/d/src', 'NEWNEW');
        await fs.flushFolder('/d');
        return fs;
      }

      test('writeFile on an existing file truncates first; a crash after '
          'that leaves it empty or as it was', () async {
        final fs = await diskWithOld();
        fs.failAt(2);
        await expectLater(
          fs.writeFile('/d/dest', bytes('NEWNEW')),
          throwsA(isA<SimulatedCrash>()),
        );
        expect((await files(fs.afterKill()))['/d/dest'], '');
        final contents = {
          for (final state in fs.crashStates()) (await files(state))['/d/dest'],
        };
        expect(contents, {'OLDOLD', ''});
      });

      test('writeFile on a new name links the empty file first; a crash '
          'after that leaves it empty or absent', () async {
        final fs = await diskWithOld();
        fs.failAt(2);
        await expectLater(
          fs.writeFile('/d/fresh', bytes('NEWNEW')),
          throwsA(isA<SimulatedCrash>()),
        );
        expect((await files(fs.afterKill()))['/d/fresh'], '');
        final contents = {
          for (final state in fs.crashStates())
            (await files(state))['/d/fresh'],
        };
        expect(contents, {null, ''});
      });

      test('copyFile onto an existing file truncates first; a crash after '
          'that leaves it empty or as it was', () async {
        final fs = await diskWithOld();
        fs.failAt(2);
        await expectLater(
          fs.copyFile('/d/src', '/d/dest'),
          throwsA(isA<SimulatedCrash>()),
        );
        expect((await files(fs.afterKill()))['/d/dest'], '');
        final contents = {
          for (final state in fs.crashStates()) (await files(state))['/d/dest'],
        };
        expect(contents, {'OLDOLD', ''});
      });

      test('copyFile to a new name links the empty file first; a crash '
          'after that leaves it empty or absent', () async {
        final fs = await diskWithOld();
        fs.failAt(2);
        await expectLater(
          fs.copyFile('/d/src', '/d/fresh'),
          throwsA(isA<SimulatedCrash>()),
        );
        expect((await files(fs.afterKill()))['/d/fresh'], '');
        final contents = {
          for (final state in fs.crashStates())
            (await files(state))['/d/fresh'],
        };
        expect(contents, {null, ''});
      });

      test('a completed call makes two mutations', () async {
        final fs = await diskWithOld();
        final before = fs.mutations;
        await fs.writeFile('/d/dest', bytes('x'));
        expect(fs.mutations - before, 2);
        await fs.copyFile('/d/src', '/d/dest');
        expect(fs.mutations - before, 4);
      });
    });

    test('flushFile makes the data durable and nothing else', () async {
      final fs = await diskWithFolder();
      final w = await fs.openWrite('/d/a');
      await w.add(bytes('data'));
      await w.close();
      await fs.flushFile('/d/a');
      final contents = {
        for (final state in fs.crashStates()) (await files(state))['/d/a'],
      };
      expect(contents, {null, 'data'});
    });

    test('flushFolder makes the entry operations durable, in order', () async {
      final fs = await diskWithFolder();
      await writeDurable(fs, '/d/a', 'x');
      await fs.renameOver('/d/a', '/d/b');
      await fs.flushFolder('/d');
      final states = fs.crashStates();
      expect(states, hasLength(1));
      expect(await files(states.single), {'/d/b': 'x'});
    });

    test('an operation that no longer applies is skipped', () async {
      final fs = await diskWithFolder();
      await fs.writeFile('/d/tmp', bytes('x'));
      await fs.renameOver('/d/tmp', '/d/new');
      final names = {
        for (final state in fs.crashStates())
          (await files(state)).keys.toList().toString(),
      };
      expect(names, {'[]', '[/d/tmp]', '[/d/new]'});
    });

    test('a rename across folders is a link and an unlink that cannot persist '
        'without it', () async {
      final fs = await diskWithFolder();
      await fs.createFolder('/e');
      await fs.writeFile('/d/a', bytes('x'));
      await fs.flushFolder('/');
      await fs.flushFolder('/d');
      await fs.renameOver('/d/a', '/e/a');
      final names = {
        for (final state in fs.crashStates())
          (await files(state)).keys.toList().toString(),
      };
      expect(names, {'[/d/a]', '[/e/a]', '[/d/a, /e/a]'});
    });

    test('flushing the source folder of a rename makes its link durable, '
        'flushing the destination folder leaves the unlink pending', () async {
      Future<VolatileFileSystem> renamed() async {
        final fs = await diskWithFolder();
        await fs.createFolder('/e');
        await fs.writeFile('/d/a', bytes('x'));
        await fs.flushFile('/d/a');
        await fs.flushFolder('/');
        await fs.flushFolder('/d');
        await fs.renameOver('/d/a', '/e/a');
        return fs;
      }

      Future<Set<String>> afterFlushOf(String folder) async {
        final fs = await renamed();
        await fs.flushFolder(folder);
        return {
          for (final state in fs.crashStates())
            (await files(state)).keys.toList().toString(),
        };
      }

      expect(await afterFlushOf('/d'), {'[/e/a]'});
      expect(await afterFlushOf('/e'), {'[/d/a, /e/a]', '[/e/a]'});
    });

    test('no crash state of a rename across folders has the file under '
        'neither name', () async {
      final fs = await diskWithFolder();
      await fs.createFolder('/e');
      await fs.writeFile('/d/a', bytes('x'));
      await fs.flushFile('/d/a');
      await fs.flushFolder('/');
      await fs.flushFolder('/d');
      await fs.renameOver('/d/a', '/e/a');
      final names = {
        for (final state in fs.crashStates())
          (await files(state)).keys.toList().toString(),
      };
      expect(names, isNot(contains('[]')));
      expect(names, {'[/d/a]', '[/e/a]', '[/d/a, /e/a]'});
    });

    test('a rename between two names of one file changes nothing and '
        'succeeds', () async {
      final fs = await diskWithFolder();
      await fs.createFolder('/e');
      await fs.writeFile('/d/a', bytes('x'));
      await fs.flushFile('/d/a');
      await fs.flushFolder('/');
      await fs.flushFolder('/d');
      await fs.renameOver('/d/a', '/e/a');
      final both = <VolatileFileSystem>[];
      for (final state in fs.crashStates()) {
        if ((await files(state)).length == 2) both.add(state);
      }
      expect(both, hasLength(1), reason: 'the state with both names');
      final state = both.single;

      await state.renameOver('/d/a', '/e/a');

      expect(await files(state), {'/d/a': 'x', '/e/a': 'x'});
      for (final after in state.crashStates()) {
        expect(await files(after), {'/d/a': 'x', '/e/a': 'x'});
      }
    });

    test('deleteFile is a pending unlink', () async {
      final fs = await diskWithFolder();
      await fs.writeFile('/d/a', bytes('x'));
      await fs.flushFolder('/d');
      await fs.deleteFile('/d/a');
      expect(await files(fs), isEmpty);
      final names = {
        for (final state in fs.crashStates())
          (await files(state)).keys.toList().toString(),
      };
      expect(names, {'[]', '[/d/a]'});
    });

    test('a recursive deleteFolder removes each entry on its own: a state may '
        'keep any of them, and one that lost the folder shows none', () async {
      final fs = await diskWithFolder();
      await fs.createFolder('/d/sub');
      await writeDurable(fs, '/d/a', 'a');
      await writeDurable(fs, '/d/b', 'b');
      await writeDurable(fs, '/d/sub/c', 'c');
      fs.settle();
      final before = fs.mutations;
      await fs.deleteFolder('/d', recursive: true);
      expect(fs.mutations - before, 1);
      expect(await files(fs), isEmpty);
      expect(await fs.folderExists('/d'), isFalse);
      expect(await describe(fs.crashStates()), {
        '',
        '/d/a=a',
        '/d/b=b',
        '/d/sub/c=c',
        '/d/a=a /d/b=b',
        '/d/a=a /d/sub/c=c',
        '/d/b=b /d/sub/c=c',
        '/d/a=a /d/b=b /d/sub/c=c',
      });
      await fs.flushFolder('/');
      expect(await describe(fs.crashStates()), {''});
    });

    test('crash states are independent copies', () async {
      final fs = await diskWithFolder();
      await fs.writeFile('/d/a', bytes('x'));
      final states = fs.crashStates();
      await states.first.writeFile('/d/zzz', bytes('y'));
      expect(await files(fs), {'/d/a': 'x'});
      expect(
        await describe(states.skip(1).toList()),
        everyElement(isNot(contains('zzz'))),
      );
      for (final state in states.skip(1)) {
        expect(state.crashStates(), hasLength(1));
      }
    });

    // Each folder keeps at most 12 pending names, so the limit is reached
    // across two folders: 2^12 states for `/d` times 2^2 for `/e` is exactly
    // the limit, and one more name in `/e` doubles it past it.
    test('more than 16384 states throws, 16384 does not', () async {
      Future<VolatileFileSystem> withTwoFolders(int inE) async {
        final fs = await diskWithFolder();
        await fs.createFolder('/e');
        fs.settle();
        for (var i = 0; i < 12; i++) {
          await writeDurable(fs, '/d/f$i', 'x');
        }
        for (var i = 0; i < inE; i++) {
          await writeDurable(fs, '/e/f$i', 'x');
        }
        return fs;
      }

      expect((await withTwoFolders(2)).crashStates(), hasLength(16384));

      final tooMany = await withTwoFolders(3);
      expect(
        tooMany.crashStates,
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('16384'),
          ),
        ),
      );
    });

    test('three-way data choices count toward the limit', () async {
      final fs = await diskWithFolder();
      for (var i = 0; i < 8; i++) {
        final w = await fs.openWrite('/d/f$i');
        await w.add(bytes('data'));
        await w.close();
      }
      expect(fs.crashStates, throwsStateError);
    });
  });

  group('afterKill', () {
    test('equals the visible state and has nothing pending', () async {
      final fs = await diskWithFolder();
      await fs.writeFile('/d/a', bytes('one'));
      final w = await fs.openWrite('/d/b');
      await w.add(bytes('two'));
      await w.close();
      await fs.renameOver('/d/a', '/d/c');
      final killed = fs.afterKill();
      expect(await files(killed), await files(fs));
      expect(await files(fs), {'/d/b': 'two', '/d/c': 'one'});
      expect(killed.crashStates(), hasLength(1));
    });
  });

  group('failAt', () {
    test('stops the n-th mutation and every call after it', () async {
      final fs = await diskWithFolder();
      final before = fs.mutations;
      fs.failAt(3);
      await fs.writeFile('/d/a', bytes('1'));
      await expectLater(
        fs.writeFile('/d/b', bytes('2')),
        throwsA(isA<SimulatedCrash>()),
      );
      await expectLater(
        fs.writeFile('/d/c', bytes('3')),
        throwsA(isA<SimulatedCrash>()),
      );
      await expectLater(fs.fileExists('/d/a'), throwsA(isA<SimulatedCrash>()));
      expect(fs.mutations - before, 3);
      final disk = await files(fs.afterKill());
      expect(disk, {'/d/a': '1'});
    });

    test('failAt(1) stops the very next mutation', () async {
      final fs = VolatileFileSystem();
      fs.failAt(1);
      await expectLater(fs.createFolder('/d'), throwsA(isA<SimulatedCrash>()));
      expect(await fs.afterKill().folderExists('/d'), isFalse);
    });

    test('reads are not mutations', () async {
      final fs = await diskWithFolder();
      await fs.writeFile('/d/a', bytes('1'));
      final count = fs.mutations;
      await fs.fileExists('/d/a');
      await fs.readFile('/d/a');
      await fs.statFile('/d/a');
      expect(fs.mutations, count);
    });

    test('a call run once tells how many crash points it has', () async {
      Future<void> call(VolatileFileSystem fs) async {
        await fs.createFolder('/d');
        final w = await fs.openWrite('/d/t');
        await w.add(bytes('x'));
        await w.close();
        await fs.renameOver('/d/t', '/d/k');
      }

      final probe = VolatileFileSystem();
      await call(probe);
      final points = probe.mutations;
      expect(points, 5);
      for (var n = 1; n <= points; n++) {
        final fs = VolatileFileSystem();
        fs.failAt(n);
        await expectLater(call(fs), throwsA(isA<SimulatedCrash>()));
        expect(fs.mutations, n);
      }
    });

    test('the port members for backup and tombstones are inert', () async {
      final fs = VolatileFileSystem();
      expect(await fs.excludeFromBackup('/d'), isFalse);
      await fs.sweepTombstones('/d', isTombstone: (_) => true);
      expect(fs.mutations, 0);
      expect(fs, isA<FileSystemOs>());
    });
  });

  group('throwAt', () {
    final error = FileSystemException('No space left on device', '/d/a');

    test('stops the n-th mutation with the error and nothing else', () async {
      final fs = await diskWithFolder();
      fs.throwAt(2, error);
      await fs.createFolder('/d/a');
      await expectLater(fs.createFolder('/d/b'), throwsA(same(error)));
      await fs.createFolder('/d/c');
      expect(await fs.folderExists('/d/a'), isTrue);
      expect(await fs.folderExists('/d/b'), isFalse);
      expect(await fs.folderExists('/d/c'), isTrue);
    });

    test('the call that throws did not happen', () async {
      final fs = await diskWithFolder();
      fs.throwAt(1, error);
      await expectLater(fs.createFolder('/d/x'), throwsA(same(error)));
      expect(await fs.folderExists('/d/x'), isFalse);
      await fs.createFolder('/d/x');
      expect(await fs.folderExists('/d/x'), isTrue);
    });

    test(
      'counts mutations from now, a call with two mutations included',
      () async {
        final fs = await diskWithFolder();
        fs.throwAt(2, error);
        await expectLater(
          fs.writeFile('/d/a', bytes('x')),
          throwsA(same(error)),
        );
        expect((await files(fs))['/d/a'], '');
      },
    );

    test('is not a crash: the disk lives on and no state is lost', () async {
      final fs = await diskWithFolder();
      fs.throwAt(1, error);
      await expectLater(fs.writeFile('/d/a', bytes('x')), throwsA(same(error)));
      await fs.writeFile('/d/b', bytes('y'));
      expect((await files(fs))['/d/b'], 'y');
    });

    test('refuses n below 1', () {
      expect(() => VolatileFileSystem().throwAt(0, error), throwsArgumentError);
    });
  });

  group('throwOnRead', () {
    final error = FileSystemException('Permission denied', '/d/a');

    test('every read of the content throws, the file still exists, other '
        'paths read', () async {
      final fs = await diskWithFolder();
      await fs.writeFile('/d/a', bytes('abc'));
      await fs.writeFile('/d/b', bytes('xyz'));
      fs.throwOnRead('/d/a', error);
      await expectLater(fs.readFile('/d/a'), throwsA(same(error)));
      await expectLater(
        fs.readFileRange('/d/a', start: 0, length: 1),
        throwsA(same(error)),
      );
      await expectLater(fs.openRead('/d/a').toList(), throwsA(same(error)));
      expect(await fs.fileExists('/d/a'), isTrue);
      expect((await fs.statFile('/d/a'))!.size, 3);
      expect(String.fromCharCodes(await fs.readFile('/d/b')), 'xyz');
    });

    test('with existence, the existence checks and facts throw too', () async {
      final fs = await diskWithFolder();
      await fs.writeFile('/d/a', bytes('abc'));
      fs.throwOnRead('/d/a', error, existence: true);
      await expectLater(fs.statFile('/d/a'), throwsA(same(error)));
      await expectLater(fs.fileExists('/d/a'), throwsA(same(error)));
      await expectLater(fs.readFile('/d/a'), throwsA(same(error)));
    });

    test('a folder listing throws', () async {
      final fs = await diskWithFolder();
      fs.throwOnRead('/d', error);
      await expectLater(
        fs.listFolder('/d', recursive: false).toList(),
        throwsA(same(error)),
      );
      expect(await fs.folderExists('/d'), isTrue);
      fs.throwOnRead('/d', error, existence: true);
      await expectLater(fs.folderExists('/d'), throwsA(same(error)));
    });

    test('a stream that has begun fails at its next chunk', () async {
      final fs = await diskWithFolder();
      await fs.writeFile('/d/a', bytes('abc'));
      final chunks = StreamIterator(fs.openRead('/d/a'));
      expect(await chunks.moveNext(), isTrue);
      fs.throwOnRead('/d/a', error);
      await expectLater(chunks.moveNext(), throwsA(same(error)));
    });

    test('writes are not reads', () async {
      final fs = await diskWithFolder();
      fs.throwOnRead('/d/a', error);
      await fs.writeFile('/d/a', bytes('abc'));
      expect(fs.mutations, greaterThan(0));
    });
  });
}
