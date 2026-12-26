import 'dart:io';
import 'dart:typed_data';

// Import the native impl directly (not via the barrel) so the test can
// reach FileSystemBackend's static constants. The barrel hides them on purpose.
import 'package:cellar/src/backends/file_system/file_system_backend.dart';
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart'
    show fileSystemBackendWithSeams;
import 'package:cellar/src/backends/file_system/os/platform/ios/ios_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/platform/macos/macos_file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/shared/darwin/darwin_backup_exclusion.dart';
import 'package:cellar/src/cellar/default_backend/default_backend_io.dart';
import 'package:cellar/src/cellar/storage_roots.dart';
import 'package:cellar/src/testing/kit/list_all.dart';
import 'package:test/test.dart';

import '../../harness/temp_dir.dart';

final class _RemovalFailOs extends MacosFileSystemOs {
  bool fail = true;
  int removals = 0;

  @override
  Future<void> removeOwnExclusion(String directoryPath) async {
    removals++;
    if (fail) {
      throw FileSystemException('removexattr refused', directoryPath);
    }
    await super.removeOwnExclusion(directoryPath);
  }
}

/// A macOS seam whose property-layer write behaves like the system's: it
/// re-applies the exclusion once after a removal removes it.
final class _ReapplyingExclusionOs extends MacosFileSystemOs {
  bool _reapply = false;

  @override
  Future<bool> setExclusion(String directoryPath) async {
    final ok = await super.setExclusion(directoryPath);
    if (ok) _reapply = true;
    return ok;
  }

  @override
  Future<void> removeOwnExclusion(String directoryPath) async {
    await super.removeOwnExclusion(directoryPath);
    if (_reapply) {
      _reapply = false;
      await super.setExclusion(directoryPath);
    }
  }
}

/// Platform-specific behavior:
///   - Windows tombstone delete-while-open workaround
///   - iOS/macOS iCloud / Time Machine backup exclusion via xattr
///
/// Most of these can only be observed end-to-end on the right platform,
/// so the test asserts behavior we can verify on every platform (no
/// crashes, listings exclude tombstone files, the leftover sweep is safe
/// to call always).
void registerFileSystemQuirksTests() {
  group('platform quirks of the filesystem', () {
    late Directory tempDir;
    late FileSystemBackend backend;

    setUp(() async {
      tempDir = await makeTempDir('platform_');
      backend = FileSystemBackend(tempDir.path);
    });

    tearDown(() async {
      await backend.dispose();
      if (tempDir.existsSync()) await tempDir.delete(recursive: true);
    });

    group('FileSystemBackend.sweep', () {
      test('is safe to call on a fresh directory', () async {
        await backend.capabilities.leftovers!.sweep(); // does not throw
      });

      test(
        'is safe to call when there are real files but no tombstones',
        () async {
          await backend.write('a', Uint8List.fromList([1, 2, 3]));
          await backend.capabilities.leftovers!.sweep();
          expect(await backend.exists('a'), isTrue);
        },
      );

      test('removes a leftover tombstone file when called', () async {
        // Drop a fake tombstone into the directory.
        final fake = File(
          '${tempDir.path}/leftover${FileSystemBackend.tombstoneSuffix}0123456789abc',
        );
        await fake.writeAsBytes([0]);
        expect(await fake.exists(), isTrue);

        // Tombstones are swept on every system: a store moved between systems
        // carries them.
        await backend.capabilities.leftovers!.sweep();
        expect(await fake.exists(), isFalse);
      });
    });

    group('listings exclude tombstone files', () {
      test('list does not return tombstone files as user objects', () async {
        // Write a real file and a fake tombstone in the same directory.
        await backend.write('real', Uint8List.fromList([1]));
        final fake = File(
          '${tempDir.path}/real${FileSystemBackend.tombstoneSuffix}0123456789abc',
        );
        await fake.writeAsBytes([0]);

        final results = await backend.list('');
        final keys = results.map((i) => i.key).toList();
        expect(keys, contains('real'));
        for (final k in keys) {
          expect(
            k.contains(FileSystemBackend.tombstoneSuffix),
            isFalse,
            reason: 'tombstone leaked into list(): $k',
          );
        }
      });
    });

    group('excludeFromBackup flag', () {
      test(
        'default constructor (excludeFromBackup: false) writes work normally',
        () async {
          final b = FileSystemBackend(
            tempDir.path,
          ); // excludeFromBackup defaults to false
          addTearDown(b.dispose);
          await b.write('a', Uint8List.fromList([1, 2, 3]));
          expect(await b.read('a'), Uint8List.fromList([1, 2, 3]));
        },
      );

      test(
        'excludeFromBackup: true writes work normally on every platform',
        () async {
          // The xattr may fail to be set on iOS/macOS, unreported. On other platforms it's
          // a documented no-op. Either way, normal operations succeed.
          final b = FileSystemBackend(
            '${tempDir.path}/no_backup',
            excludeFromBackup: true,
          );
          addTearDown(b.dispose);
          await b.write('a', Uint8List.fromList([1, 2, 3]));
          expect(await b.read('a'), Uint8List.fromList([1, 2, 3]));
        },
      );

      test('excludeFromBackup: true on macOS sets the Time Machine sticky exclusion', () async {
        // Only meaningful on macOS. Skip elsewhere.
        if (!Platform.isMacOS) return;

        final dir = '${tempDir.path}/no_backup_mac';
        final b = FileSystemBackend(dir, excludeFromBackup: true);
        addTearDown(b.dispose);
        // First write applies the exclusion lazily.
        await b.write('a', Uint8List.fromList([1]));

        // Read the STICKY exclusion attribute back through the OS —
        // `tmutil isexcluded` would also report inherited exclusions
        // (system temp dirs are excluded wholesale), which proves
        // nothing about our call.
        final result = await Process.run('xattr', [
          '-p',
          'com.apple.metadata:com_apple_backup_excludeItem',
          dir,
        ]);
        expect(
          result.exitCode,
          0,
          reason:
              'the first write must stamp the sticky exclusion attr '
              '(stderr: ${result.stderr})',
        );
      });

      test(
        'excludeFromBackup default false sets NO exclusion on macOS',
        () async {
          if (!Platform.isMacOS) return;

          final dir = '${tempDir.path}/with_backup_mac';
          final b = FileSystemBackend(dir); // default excludeFromBackup: false
          addTearDown(b.dispose);
          await b.write('a', Uint8List.fromList([1]));

          final result = await Process.run('xattr', [
            '-p',
            'com.apple.metadata:com_apple_backup_excludeItem',
            dir,
          ]);
          // Non-zero means the attribute is absent — that's what we want.
          expect(result.exitCode, isNot(0));
        },
      );
    });

    group('turning excludeFromBackup back on', () {
      final bytes = Uint8List.fromList([1, 2, 3]);
      final apple = Platform.isMacOS || Platform.isIOS;
      final skipUnlessApple = apple ? null : 'needs an Apple host';

      DarwinBackupExclusion appleOs() =>
          (Platform.isIOS ? IosFileSystemOs() : MacosFileSystemOs())
              as DarwinBackupExclusion;

      StorageRoots rootsIn(String dir) =>
          StorageRoots(persistent: '$dir/support', purgeable: '$dir/cache');

      test('a changed setting writes and reads back on every system', () async {
        final root = '${tempDir.path}/both_ways';
        final first = FileSystemBackend(root, excludeFromBackup: true);
        addTearDown(first.dispose);
        await first.write('a', bytes);
        final reopened = FileSystemBackend(root);
        addTearDown(reopened.dispose);
        await reopened.exists('a');
        await reopened.write('b', bytes);
        expect(await reopened.read('a'), bytes);
        expect(await reopened.read('b'), bytes);
      });

      test(
        'turning excludeFromBackup off and back on removes the exclusion',
        () async {
          final roots = rootsIn(tempDir.path);
          final folder = '${roots.persistent}/app/main';
          final off = await initBackendForBucket(
            name: 'app',
            bucket: 'main',
            purgeable: false,
            excludeFromBackup: true,
            roots: roots,
          );
          addTearDown(off.dispose);
          await off.write('a', bytes);
          expect(await appleOs().isExcludedFromBackup(folder), isTrue);

          final restored = await initBackendForBucket(
            name: 'app',
            bucket: 'main',
            purgeable: false,
            roots: roots,
          );
          addTearDown(restored.dispose);
          await restored.exists('a');
          expect(await appleOs().isExcludedFromBackup(folder), isFalse);
          expect(await restored.read('a'), bytes);
        },
        skip: skipUnlessApple,
      );

      test('an exclusion set outside cellar survives an open with the default excludeFromBackup', () async {
        final roots = rootsIn(tempDir.path);
        final folder = '${roots.persistent}/app/main';
        await Directory(folder).create(recursive: true);
        final os = appleOs();
        // The first open by this version, before the exclusion is set.
        final first = await initBackendForBucket(
          name: 'app',
          bucket: 'main',
          purgeable: false,
          roots: roots,
        );
        addTearDown(first.dispose);
        await first.exists('a');
        await os.setExclusion(folder);
        expect(await os.isExcludedFromBackup(folder), isTrue);

        final second = await initBackendForBucket(
          name: 'app',
          bucket: 'main',
          purgeable: false,
          roots: roots,
        );
        addTearDown(second.dispose);
        await second.exists('a');
        expect(await os.isExcludedFromBackup(folder), isTrue);
      }, skip: skipUnlessApple);

      test('an exclusion cellar has only met at opens with false stays, and the folder gains no mark', () async {
        final roots = rootsIn(tempDir.path);
        final folder = '${roots.persistent}/app/main';
        await Directory(folder).create(recursive: true);
        final os = appleOs();
        expect(
          await os.writeRawAttribute(
            folder,
            'com.apple.metadata:com_apple_backup_excludeItem',
            Platform.isIOS ? iosExclusionValue : macosExclusionValue,
          ),
          isTrue,
        );

        for (var open = 0; open < 2; open++) {
          final off = await initBackendForBucket(
            name: 'app',
            bucket: 'main',
            purgeable: false,
            roots: roots,
          );
          await off.exists('a');
          await off.dispose();
          expect(await os.isExcludedFromBackup(folder), isTrue);
        }
        expect(
          await os.readRawAttribute(folder, DarwinBackupExclusion.ownMark),
          isNull,
        );
      }, skip: skipUnlessApple);

      test('an exclusion the app sets, found on the folder by an open with true, is cellar\'s from then on: a later open with false takes it off', () async {
        final roots = rootsIn(tempDir.path);
        final folder = '${roots.persistent}/app/main';
        await Directory(folder).create(recursive: true);
        final os = appleOs();
        final notices = <String>[];
        final before = fileSystemBackendWithSeams(
          folder,
          os: os,
          onNotice: (notice) => notices.add(notice.message),
        );
        addTearDown(before.dispose);
        await before.exists('a');

        await os.setExclusion(folder);
        final on = fileSystemBackendWithSeams(
          folder,
          os: os,
          excludeFromBackup: true,
          onNotice: (notice) => notices.add(notice.message),
        );
        addTearDown(on.dispose);
        await on.exists('a');
        expect(await os.isExcludedFromBackup(folder), isTrue);

        final off = fileSystemBackendWithSeams(
          folder,
          os: os,
          onNotice: (notice) => notices.add(notice.message),
        );
        addTearDown(off.dispose);
        await off.exists('a');
        expect(await os.isExcludedFromBackup(folder), isFalse);
        expect(notices, isEmpty);
      }, skip: skipUnlessApple);

      test('an exclusion the app sets after an open with false survives the next one', () async {
        final roots = rootsIn(tempDir.path);
        final folder = '${roots.persistent}/app/main';
        await Directory(folder).create(recursive: true);
        final os = appleOs();
        final first = await initBackendForBucket(
          name: 'app',
          bucket: 'main',
          purgeable: false,
          roots: roots,
        );
        await first.exists('a');
        await first.dispose();
        await os.setExclusion(folder);
        expect(await os.isExcludedFromBackup(folder), isTrue);

        final second = await initBackendForBucket(
          name: 'app',
          bucket: 'main',
          purgeable: false,
          roots: roots,
        );
        await second.exists('a');
        await second.dispose();
        expect(await os.isExcludedFromBackup(folder), isTrue);
        expect(
          await os.readRawAttribute(folder, DarwinBackupExclusion.ownMark),
          isNull,
        );
      }, skip: skipUnlessApple);

      test('an unmarked exclusion that an open with true takes over is taken off by the next open with false', () async {
        final roots = rootsIn(tempDir.path);
        final folder = '${roots.persistent}/app/main';
        await Directory(folder).create(recursive: true);
        final os = appleOs();
        expect(
          await os.writeRawAttribute(
            folder,
            'com.apple.metadata:com_apple_backup_excludeItem',
            Platform.isIOS ? iosExclusionValue : macosExclusionValue,
          ),
          isTrue,
        );

        final on = await initBackendForBucket(
          name: 'app',
          bucket: 'main',
          purgeable: false,
          excludeFromBackup: true,
          roots: roots,
        );
        await on.exists('a');
        await on.dispose();
        expect(await os.isExcludedFromBackup(folder), isTrue);
        expect(
          await os.readRawAttribute(folder, DarwinBackupExclusion.ownMark),
          isNotNull,
        );

        final off = await initBackendForBucket(
          name: 'app',
          bucket: 'main',
          purgeable: false,
          roots: roots,
        );
        await off.exists('a');
        await off.dispose();
        expect(await os.isExcludedFromBackup(folder), isFalse);
        expect(
          await os.readRawAttribute(folder, DarwinBackupExclusion.ownMark),
          isNull,
        );
      }, skip: skipUnlessApple);

      test('an open with true whose mark cannot be set leaves the folder excluded and tells nothing; the next open with true marks it', () async {
        final root = '${tempDir.path}/unmarkable';
        await Directory(root).create(recursive: true);
        final os = appleOs();
        expect(
          await os.writeRawAttribute(
            root,
            'com.apple.metadata:com_apple_backup_excludeItem',
            Platform.isIOS ? iosExclusionValue : macosExclusionValue,
          ),
          isTrue,
        );
        addTearDown(() => Process.runSync('chmod', ['755', root]));
        expect((await Process.run('chmod', ['555', root])).exitCode, 0);

        final notes = <String>[];
        final refused = FileSystemBackend(
          root,
          excludeFromBackup: true,
          onNotice: (notice) => notes.add(notice.message),
        );
        await refused.exists('a');
        await refused.dispose();
        expect(await os.isExcludedFromBackup(root), isTrue);
        expect(
          await os.readRawAttribute(root, DarwinBackupExclusion.ownMark),
          isNull,
        );
        expect(notes, isEmpty);

        expect((await Process.run('chmod', ['755', root])).exitCode, 0);
        final marked = FileSystemBackend(
          root,
          excludeFromBackup: true,
          onNotice: (notice) => notes.add(notice.message),
        );
        await marked.exists('a');
        await marked.dispose();
        expect(await os.isExcludedFromBackup(root), isTrue);
        expect(
          await os.readRawAttribute(root, DarwinBackupExclusion.ownMark),
          isNotNull,
        );
        expect(notes, isEmpty);
      }, skip: skipUnlessApple);

      test('a folder that does not exist yet gets its exclusion at the first write', () async {
        final root = '${tempDir.path}/late';
        final os = appleOs();
        final off = FileSystemBackend(root, excludeFromBackup: true);
        addTearDown(off.dispose);
        await off.exists('a');
        expect(Directory(root).existsSync(), isFalse);

        await off.write('a', bytes);
        expect(await os.isExcludedFromBackup(root), isTrue);

        final offAgain = FileSystemBackend(root);
        await offAgain.exists('a');
        expect(await os.isExcludedFromBackup(root), isFalse);
        await offAgain.dispose();
      }, skip: skipUnlessApple);

      test('a backend used directly applies its backup setting at its first '
          'operation, with no call', () async {
        final root = '${tempDir.path}/direct_open';
        await Directory(root).create();
        final os = appleOs();
        final on = FileSystemBackend(root, excludeFromBackup: true);
        await on.exists('a');
        expect(await os.isExcludedFromBackup(root), isTrue);
        await on.dispose();

        final off = FileSystemBackend(root);
        await off.exists('a');
        expect(await os.isExcludedFromBackup(root), isFalse);
        await off.dispose();
      }, skip: skipUnlessApple);

      test('a failed removal keeps the folder excluded, tells onNotice, and '
          'the next open retries', () async {
        final roots = rootsIn(tempDir.path);
        final folder = '${roots.persistent}/app/main';
        await Directory(folder).create(recursive: true);
        final os = _RemovalFailOs();
        await os.setExclusion(folder);
        final marking = fileSystemBackendWithSeams(
          folder,
          os: os,
          excludeFromBackup: true,
        );
        await marking.exists('a');
        await marking.dispose();
        final notices = <String>[];
        final first = fileSystemBackendWithSeams(
          folder,
          os: os,
          onNotice: (notice) => notices.add(notice.message),
        );
        addTearDown(first.dispose);
        await first.exists('a');
        expect(notices, hasLength(1));
        expect(
          notices.single,
          contains('could not return the bucket at $folder'),
        );
        expect(os.removals, 1);
        expect(await os.isExcludedFromBackup(folder), isTrue);

        os.fail = false;
        final second = fileSystemBackendWithSeams(
          folder,
          os: os,
          onNotice: (notice) => notices.add(notice.message),
        );
        addTearDown(second.dispose);
        await second.exists('a');
        expect(os.removals, 2);
        expect(notices, hasLength(1));
        expect(await os.isExcludedFromBackup(folder), isFalse);
      }, skip: skipUnlessApple);

      test('a property-layer write that re-applies after a removal is not '
          'triggered by cellar\'s raw write', () async {
        final roots = rootsIn(tempDir.path);
        final folder = '${roots.persistent}/app/main';
        await Directory(folder).create(recursive: true);
        final os = _ReapplyingExclusionOs();
        final notices = <String>[];
        final on = fileSystemBackendWithSeams(
          folder,
          os: os,
          excludeFromBackup: true,
          onNotice: (notice) => notices.add(notice.message),
        );
        addTearDown(on.dispose);
        await on.exists('a');
        expect(await os.isExcludedFromBackup(folder), isTrue);

        final off = fileSystemBackendWithSeams(
          folder,
          os: os,
          onNotice: (notice) => notices.add(notice.message),
        );
        addTearDown(off.dispose);
        await off.exists('a');
        expect(notices, isEmpty);
        expect(await os.isExcludedFromBackup(folder), isFalse);
        expect(
          await os.readRawAttribute(folder, DarwinBackupExclusion.ownMark),
          isNull,
        );
      }, skip: skipUnlessApple);

      test('two instances opening at once leave the folder included', () async {
        final roots = rootsIn(tempDir.path);
        final folder = '${roots.persistent}/app/main';
        await Directory(folder).create(recursive: true);
        final os = appleOs();
        await os.setExclusion(folder);
        final marking = fileSystemBackendWithSeams(
          folder,
          os: os,
          excludeFromBackup: true,
        );
        await marking.exists('a');
        await marking.dispose();
        final notices = <String>[];
        final first = fileSystemBackendWithSeams(
          folder,
          os: os,
          onNotice: (notice) => notices.add(notice.message),
        );
        addTearDown(first.dispose);
        final second = fileSystemBackendWithSeams(
          folder,
          os: os,
          onNotice: (notice) => notices.add(notice.message),
        );
        addTearDown(second.dispose);
        await Future.wait([first.exists('a'), second.exists('a')]);
        expect(notices, isEmpty);
        expect(await os.isExcludedFromBackup(folder), isFalse);
      }, skip: skipUnlessApple);

      test(
        'a renamed excluded folder takes the setting off at its new path',
        () async {
          final roots = rootsIn(tempDir.path);
          final folder = '${roots.persistent}/app/main';
          final renamed = '${roots.persistent}/app/moved';
          await Directory(folder).create(recursive: true);
          final os = appleOs();
          final on = fileSystemBackendWithSeams(
            folder,
            os: os,
            excludeFromBackup: true,
          );
          await on.exists('a');
          await on.write('k', bytes);
          await on.dispose();
          expect(await os.isExcludedFromBackup(folder), isTrue);

          await Directory(folder).rename(renamed);
          final off = fileSystemBackendWithSeams(renamed, os: os);
          addTearDown(off.dispose);
          await off.exists('k');
          expect(await os.isExcludedFromBackup(renamed), isFalse);
        },
        skip: skipUnlessApple,
      );
    });
  });
}
