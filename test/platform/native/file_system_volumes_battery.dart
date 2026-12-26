/// Volumes on the filesystem: a folder under the reserved folder that an
/// engine rewrites in place, fenced by an incarnation id, never seen by an
/// object operation.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/backend.dart' show VolumeHost;
import 'package:cellar/cellar.dart';
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/backends/file_system/os/platform/linux/linux_file_system_os.dart';
import 'package:test/test.dart';

import '../../harness/step_log.dart';
import '../../harness/system_path.dart';
import '../../harness/temp_dir.dart';
import '../../harness/timeouts.dart';
import '../../harness/volatile_file_system.dart';
import 'cellar_at_path.dart';

const _bound = Duration(seconds: 20);

Uint8List _bytes(int length, [int value = 7]) =>
    Uint8List.fromList(List.filled(length, value));

/// What an engine does: write [bytes] into the file [name] of [volume].
Future<void> _engineWrites(Volume volume, String name, List<int> bytes) async {
  final file = File('${(volume as VolumeDirectory).path}/$name');
  await file.parent.create(recursive: true);
  await file.writeAsBytes(bytes, flush: true);
}

/// Every file under [volume] with its bytes, by its path below the volume,
/// with `/` between its parts on every platform.
Map<String, List<int>> _filesOf(Volume volume) {
  final root = (volume as VolumeDirectory).path;
  return {
    for (final entity in Directory(root).listSync(recursive: true))
      if (entity is File)
        entity.path.substring(root.length).replaceAll(r'\', '/'): entity
            .readAsBytesSync(),
  };
}

/// The real disk, where a volume's folder cannot be renamed to another
/// volume's place, as between two filesystems.
final class _TwoFilesystems extends LinuxFileSystemOs {
  @override
  Future<void> renameFolder(String fromPath, String toPath) async {
    if (fromPath.contains('/volumes/') && toPath.contains('/volumes/')) {
      throw FileSystemException(
        'cross-device',
        fromPath,
        const OSError('Invalid cross-device link', 18),
      );
    }
    return super.renameFolder(fromPath, toPath);
  }
}

void registerFileSystemVolumesTests({bool windowsStyle = false}) {
  _registerCopyNet(windowsStyle: windowsStyle);
  if (windowsStyle) return;
  group('volumes on the filesystem', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await makeTempDir('cellar_volumes_');
    });
    tearDown(() async {
      if (tempDir.existsSync()) await tempDir.delete(recursive: true);
    });

    VolumeHost hostOf(FileSystemBackend backend) =>
        backend.capabilities.volumes!;

    test(
      'the path of a volume is the folder, in the way the system writes it',
      () async {
        final backend = FileSystemBackend('${tempDir.path}/main');
        addTearDown(backend.dispose);
        final volume = await _hostOf(backend).create('db/a') as VolumeDirectory;

        expect(Uri.file(volume.path).toFilePath(), volume.path);
        expect(Directory(volume.path).existsSync(), isTrue);
        if (Platform.isWindows) expect(volume.path, isNot(contains('/')));
      },
      timeout: t(10),
    );

    group('the fence', () {
      test('a delete cuts off an engine that holds a file open, and the next '
          'volume of the key is another place', () async {
        final backend = FileSystemBackend('${tempDir.path}/main');
        addTearDown(backend.dispose);
        final host = _hostOf(backend);
        final first = await host.create('db/a') as VolumeDirectory;
        await _engineWrites(first, 'data', [1, 2, 3]);
        final file = File('${first.path}/data');
        final reader = await file.open();
        final writer = await file.open(mode: FileMode.append);
        addTearDown(() async {
          await reader.close();
          await writer.close();
        });

        VolumeInUseError? refused;
        try {
          await host.delete('db/a').boundedStep(_bound, 'the delete finishes');
        } on VolumeInUseError catch (error) {
          refused = error;
        }

        if (refused != null) {
          // The Windows outcome: the delete refused and changed nothing.
          expect(Platform.isWindows, isTrue);
          expect(refused.keys, ['db/a']);
          expect(await host.create('db/a'), first);
          await writer.writeFrom([4]);
          await writer.flush();
          expect(await file.readAsBytes(), [1, 2, 3, 4]);
          return;
        }

        // The POSIX outcome: the engine is cut off from the volume.
        await writer.writeFrom([4, 5]);
        await writer.flush();
        await reader.setPosition(0);
        expect(await reader.read(10), [
          1,
          2,
          3,
          4,
          5,
        ], reason: 'the open handles still work on the file they hold');
        expect(
          File('${first.path}/other').create(),
          throwsA(isA<FileSystemException>()),
          reason: 'the old path is gone',
        );
        final second = await host.create('db/a') as VolumeDirectory;
        expect(second.path, isNot(first.path));
        expect(
          _filesOf(second),
          isEmpty,
          reason:
              'nothing written through the old handle appears in the new '
              'volume',
        );
        expect(File('${first.path}/data').existsSync(), isFalse);
      });

      // What the documented limit says of a system that lets a folder with an
      // open file be renamed. Only the refusal of the rename is modelled for
      // two filesystems: the folders, the copy and the descriptor are real.
      for (final (name, otherBucket, crossing) in [
        ('inside one bucket', false, false),
        ('into another bucket', true, false),
        ('to another filesystem', true, true),
      ]) {
        test(
          'an engine that is open during a move $name '
          '${crossing ? 'writes into a file that is gone' : 'goes on in the '
                    'moved volume'}, and never into a new volume of the old key',
          () async {
            final os = crossing ? _TwoFilesystems() : null;
            final a = fileSystemBackendWithSeams('${tempDir.path}/a', os: os);
            final b = fileSystemBackendWithSeams('${tempDir.path}/b', os: os);
            addTearDown(a.dispose);
            addTearDown(b.dispose);
            final from = hostOf(a);
            final to = otherBucket ? hostOf(b) : from;
            final old = await from.create('db/a') as VolumeDirectory;
            await _engineWrites(old, 'data', [1, 2, 3]);
            final engine = await File('${old.path}/data')
                .open(mode: FileMode.append);

            await from
                .moveTo('db/a', to, 'db/b')
                .boundedStep(_bound, 'the move finishes');
            await engine.writeFrom([4, 5]);
            await engine.flush();
            await engine.close();

            final moved = await to.create('db/b');
            expect(_filesOf(moved), {
              '/data': crossing ? [1, 2, 3] : [1, 2, 3, 4, 5],
            });
            // An engine makes files by path while it runs, a journal for one:
            // the old folder is gone, and no later volume has its name.
            Future<void> expectOldPathGone() async {
              expect(Directory(old.path).existsSync(), isFalse);
              await expectLater(
                File('${old.path}/data-journal').create(),
                throwsA(isA<FileSystemException>()),
              );
            }

            await expectOldPathGone();
            final fresh = await from.create('db/a') as VolumeDirectory;
            expect(fresh.path, isNot(old.path));
            await expectOldPathGone();
            expect(_filesOf(fresh), isEmpty);

            // An engine that makes its folder again makes no volume of it.
            await File('${old.path}/data-journal').create(recursive: true);
            expect(await from.create('db/a'), fresh);
            expect(_filesOf(fresh), isEmpty);
            await from.delete('db/a');
            await File('${old.path}/data-journal').create(recursive: true);
            expect(await from.keys(''), otherBucket ? isEmpty : ['db/b']);
          },
          skip: Platform.isWindows
              ? 'Windows refuses the move while a file is open'
              : false,
          timeout: t(20),
        );
      }
    });

    group('one incarnation', () {
      test(
        'two instances racing at(key) always answer the same path',
        () async {
          final a = FileSystemBackend('${tempDir.path}/main');
          final b = FileSystemBackend('${tempDir.path}/main');
          addTearDown(a.dispose);
          addTearDown(b.dispose);
          for (var i = 0; i < 50; i++) {
            final key = 'race/k$i';
            final answers = await Future.wait([
              hostOf(a).create(key),
              hostOf(b).create(key),
            ]).boundedStep(_bound, 'every concurrent call finishes');
            expect(answers[0], answers[1], reason: 'round $i made two volumes');
          }
          expect((await hostOf(a).keys('')).length, 50);
        },
      );

      test('a key and a key below it are both volumes at once', () async {
        final backend = FileSystemBackend('${tempDir.path}/main');
        addTearDown(backend.dispose);
        final host = _hostOf(backend);
        final outer = await host.create('a');
        final inner = await host.create('a/b');
        expect(outer, isNot(inner));
        await _engineWrites(outer, 'x', [1]);
        await _engineWrites(inner, 'y', [2, 2]);
        expect(await host.keys(''), ['a', 'a/b']);
        expect(await host.size('a'), 1);
        expect(await host.size('a/b'), 2);
        await host.delete('a');
        expect(await host.keys(''), ['a/b']);
        expect(await host.size('a/b'), 2);
      });

      test('a volume and an object may have the same key', () async {
        final backend = FileSystemBackend('${tempDir.path}/main');
        addTearDown(backend.dispose);
        await backend.write('k', _bytes(10));
        final volume = await _hostOf(backend).create('k');
        await _engineWrites(volume, 'f', _bytes(50));
        expect(await backend.read('k'), _bytes(10));
        expect(await _hostOf(backend).size('k'), 50);
        await backend.delete('k');
        expect(await _hostOf(backend).keys(''), ['k']);
      });
    });

    group('objects never see a volume', () {
      test('listings, reads, counts and the lifecycle pass are as without '
          'volumes', () async {
        final evictionErrors = <String>[];
        Future<Cellar> open(String root) async {
          final cellar = cellarAtPath(
            root,
            name: 'objects',
            buckets: {
              'cache': const BucketConfig(
                lifecycle: Lifecycle(
                  maxBytes: 25,
                  runInterval: Duration(days: 30),
                ),
              ),
            },
            defaultBucket: 'cache',
            onLifecycleError: (failure) => evictionErrors.add(
              '${failure.bucket}/${failure.key}: ${failure.error}',
            ),
          );
          await cellar.open();
          addTearDown(cellar.disposeWithBackends);
          for (var i = 0; i < 5; i++) {
            await cellar.write('k$i', _bytes(10));
            File('$root/cache/k$i')
                .setLastModifiedSync(DateTime.utc(2020).add(Duration(days: i)));
          }
          return cellar;
        }

        // [volumes] is how many volumes were created: each is one change of the
        // store, so the mark counts it, and nothing else may differ.
        Future<Map<String, Object?>> snapshot(
          Cellar cellar,
          FileSystemBackend other, {
          int volumes = 0,
        }) async => {
          'list': [
            for (final info in await cellar.list(''))
              '${info.key}:${info.size}',
          ],
          'page': [
            for (final entry in (await cellar.listPage('', limit: 100)).entries)
              '${entry.key}:${entry.storedBytes}',
          ],
          'keys': await cellar.listKeys(''),
          'head': (await cellar.head('k3'))?.size,
          'exists': await cellar.exists('k3'),
          'read': await cellar.read('k3'),
          'stored': await cellar.storedBytes(),
          'total': await cellar.storedBytes(prefix: ''),
          'mark':
              (await other.capabilities.otherWriters!.commitToken()) - volumes,
        };

        final plain = await open('${tempDir.path}/plain');
        final withVolumes = await open('${tempDir.path}/with');
        final plainOther = FileSystemBackend('${tempDir.path}/plain/cache');
        final withOther = FileSystemBackend('${tempDir.path}/with/cache');
        addTearDown(plainOther.dispose);
        addTearDown(withOther.dispose);
        final before = await snapshot(withVolumes, withOther);
        expect(before, await snapshot(plain, plainOther));

        for (final key in ['k3', 'k0', 'db/main']) {
          final volume = await withVolumes.volumes.create(key);
          await _engineWrites(volume, 'data', _bytes(500));
          await _engineWrites(volume, 'journal', _bytes(500));
        }
        expect(
          await snapshot(withVolumes, withOther, volumes: 3),
          before,
          reason:
              'a volume at the key of an object, and an engine writing '
              'into it, change no listing, read or count, and an engine write '
              'moves no mark',
        );

        await plain.runLifecycle();
        await withVolumes.runLifecycle();
        expect(evictionErrors, isEmpty);
        expect(await withVolumes.listKeys(''), ['k3', 'k4']);
        expect(
          await snapshot(withVolumes, withOther, volumes: 3),
          await snapshot(plain, plainOther),
        );
        expect(await withVolumes.volumes.listKeys(''), [
          'db/main',
          'k0',
          'k3',
        ], reason: 'the pass evicted no volume');
        expect(await withVolumes.volumes.size('k3'), 1000);

        await withVolumes.delete('k3');
        expect(await withVolumes.volumes.size('k3'), 1000);
      });
    });

    group('the operations', () {
      late Cellar cellar;

      setUp(() async {
        cellar = cellarAtPath(
          tempDir.path,
          name: 'ops',
          buckets: {'one': const BucketConfig(), 'two': const BucketConfig()},
          defaultBucket: 'one',
        );
        await cellar.open();
        addTearDown(cellar.disposeWithBackends);
      });

      test('list answers the keys by raw prefix, sorted', () async {
        for (final key in ['b/c', 'a2', 'a/b', 'a']) {
          await cellar.volumes.create(key);
        }
        expect(await cellar.volumes.listKeys(''), ['a', 'a/b', 'a2', 'b/c']);
        expect(await cellar.volumes.listKeys('a'), ['a', 'a/b', 'a2']);
        expect(await cellar.volumes.listKeys('a/'), ['a/b']);
        expect(await cellar.volumes.listKeys('zz'), isEmpty);
        expect(await cellar.volumes.listKeys('', bucket: 'two'), isEmpty);
      });

      test('forms answers the directory form on the filesystem', () async {
        expect(await cellar.volumes.forms(), {VolumeForm.directory});
        expect(await cellar.volumes.forms(bucket: 'two'), {
          VolumeForm.directory,
        });
      });

      test('create takes the directory form or null, and refuses a form the '
          'store cannot host', () async {
        final byDefault = await cellar.volumes.create('form/a');
        final asFolder = await cellar.volumes.create(
          'form/b',
          form: VolumeForm.directory,
        );

        expect(byDefault, isA<VolumeDirectory>());
        expect(asFolder, isA<VolumeDirectory>());
        expect(
          Directory((asFolder as VolumeDirectory).path).existsSync(),
          isTrue,
        );
        await expectLater(
          cellar.volumes.create('form/c', form: VolumeForm.indexedDb),
          throwsA(isA<CapabilityMissingError>()),
        );
        expect(await cellar.volumes.listKeys('form/'), ['form/a', 'form/b']);
      });

      test('size is null for a key with none, and counts the files an engine '
          'writes, nested ones included', () async {
        expect(await cellar.volumes.size('none'), isNull);
        final volume = await cellar.volumes.create('db/main');
        expect(await cellar.volumes.size('db/main'), 0);
        await _engineWrites(volume, 'data', _bytes(5));
        await _engineWrites(volume, 'wal/segment', _bytes(7));
        expect(await cellar.volumes.size('db/main'), 12);
        await _engineWrites(volume, 'data', _bytes(9));
        expect(await cellar.volumes.size('db/main'), 16);
      });

      test('asking again answers the same volume', () async {
        expect(
          await cellar.volumes.create('db/main'),
          await cellar.volumes.create('db/main'),
        );
        expect(
          await cellar.volumes.create('db/main'),
          isNot(await cellar.volumes.create('db/main', bucket: 'two')),
        );
      });

      test('delete of a key with none is no error, and a delete removes the '
          'folders of the key', () async {
        await cellar.volumes.delete('nothing/here');
        await cellar.volumes.create('deep/er/key');
        await cellar.volumes.delete('deep/er/key');
        expect(await cellar.volumes.listKeys(''), isEmpty);
        expect(
          Directory('${tempDir.path}/one/.cellar/volumes').listSync(),
          isEmpty,
          reason: 'no folder of the key is left behind',
        );
        expect(
          Directory('${tempDir.path}/one/.cellar/trash').listSync(),
          isEmpty,
        );
      });

      test('a key follows the key rules of a write', () async {
        await expectLater(
          cellar.volumes.create('a/../b'),
          throwsA(isA<InvalidKeyError>()),
        );
        await expectLater(
          cellar.volumes.create('x.meta.json'),
          throwsA(isA<InvalidKeyError>()),
        );
      });

      for (final (label, bucket, toBucket) in [
        ('in a bucket', 'one', null),
        ('across buckets', 'one', 'two'),
      ]) {
        group(label, () {
          late Volume source;

          setUp(() async {
            source = await cellar.volumes.create('src', bucket: bucket);
            await _engineWrites(source, 'data', [1, 2, 3]);
            await _engineWrites(source, 'sub/more', [4, 5]);
          });

          test(
            'copy leaves the source and makes the destination whole',
            () async {
              await cellar.volumes.copy(
                'src',
                'dst',
                bucket: bucket,
                toBucket: toBucket,
              );
              final copy = await cellar.volumes.create('dst', bucket: toBucket);
              expect(copy, isNot(source));
              expect(_filesOf(copy), _filesOf(source));
              expect(_filesOf(copy), {
                '/data': [1, 2, 3],
                '/sub/more': [4, 5],
              });
              expect(
                Directory(
                  '${tempDir.path}/${toBucket ?? bucket}/.cellar/staging',
                ).listSync(),
                isEmpty,
              );
            },
          );

          test(
            'move leaves no source, and the destination is a new place',
            () async {
              await cellar.volumes.move(
                'src',
                'dst',
                bucket: bucket,
                toBucket: toBucket,
              );
              expect(
                await cellar.volumes.listKeys('', bucket: bucket),
                toBucket == null ? ['dst'] : isEmpty,
              );
              final moved = await cellar.volumes.create(
                'dst',
                bucket: toBucket,
              );
              expect(_filesOf(moved), {
                '/data': [1, 2, 3],
                '/sub/more': [4, 5],
              });
              final old = (source as VolumeDirectory).path;
              expect(Directory(old).existsSync(), isFalse);
              expect((moved as VolumeDirectory).path, isNot(old));
            },
          );

          test('a destination that has a volume is a KeyConflictError and '
              'nothing changes', () async {
            final other = await cellar.volumes.create('dst', bucket: toBucket);
            await _engineWrites(other, 'mine', [9]);
            for (final act in [cellar.volumes.copy, cellar.volumes.move]) {
              await expectLater(
                act('src', 'dst', bucket: bucket, toBucket: toBucket),
                throwsA(
                  isA<KeyConflictError>().having((e) => e.key, 'key', 'dst'),
                ),
              );
            }
            expect(_filesOf(other), {
              '/mine': [9],
            });
            expect(_filesOf(source), hasLength(2));
          });

          test('a source with no volume is a ObjectNotFoundError', () async {
            for (final act in [cellar.volumes.copy, cellar.volumes.move]) {
              await expectLater(
                act('absent', 'dst', bucket: bucket, toBucket: toBucket),
                throwsA(
                  isA<ObjectNotFoundError>().having(
                    (e) => e.key,
                    'key',
                    'absent',
                  ),
                ),
              );
            }
            expect(
              await cellar.volumes.listKeys('', bucket: toBucket),
              isNot(contains('dst')),
            );
          });
        });
      }

      test('copy and move across two roots', () async {
        final a = FileSystemBackend('${tempDir.path}/rootA/main');
        final b = FileSystemBackend('${tempDir.path}/rootB/main');
        addTearDown(a.dispose);
        addTearDown(b.dispose);
        final volume = await hostOf(a).create('k');
        await _engineWrites(volume, 'f', [1, 2]);

        await hostOf(a).copyTo('k', hostOf(b), 'k');
        expect(_filesOf(await hostOf(b).create('k')), {
          '/f': [1, 2],
        });
        await hostOf(a).moveTo('k', hostOf(b), 'moved');
        expect(await hostOf(a).keys(''), isEmpty);
        expect(await hostOf(b).keys(''), ['k', 'moved']);
        expect(_filesOf(await hostOf(b).create('moved')), {
          '/f': [1, 2],
        });
      });

      test('a copy to a host of another kind is an ArgumentError', () async {
        final backend = FileSystemBackend('${tempDir.path}/main');
        addTearDown(backend.dispose);
        await _hostOf(backend).create('k');
        await expectLater(
          _hostOf(backend).copyTo('k', _OtherHost(), 'k'),
          throwsArgumentError,
        );
      });

      test(
        'keys of a scope are the caller\'s, and so are the errors',
        () async {
          final scoped = cellarAtPath(
            tempDir.path,
            name: 'scoped',
            keyPrefix: 'user/u1',
          );
          await scoped.open();
          addTearDown(scoped.disposeWithBackends);
          final volume = await scoped.volumes.create('db/main');
          expect(volume.key, 'db/main');
          expect(
            (volume as VolumeDirectory).path,
            allOf(
              contains(systemPath('/.cellar/volumes/user/u1/db/main/.v')),
              endsWith(systemPath('/data')),
            ),
          );
          expect(await scoped.volumes.listKeys(''), ['db/main']);
          expect(await scoped.volumes.listKeys('db/'), ['db/main']);
          await expectLater(
            scoped.volumes.move('db/main', 'db/main'),
            throwsA(
              isA<KeyConflictError>().having((e) => e.key, 'key', 'db/main'),
            ),
          );
          await expectLater(
            scoped.volumes.copy('gone', 'x'),
            throwsA(
              isA<ObjectNotFoundError>().having((e) => e.key, 'key', 'gone'),
            ),
          );
        },
      );

      test('a bucket setting that is not a volume\'s does not apply: a size '
          'limit leaves the volume alone', () async {
        final capped = cellarAtPath(
          tempDir.path,
          name: 'capped',
          buckets: {
            'c': const BucketConfig(
              lifecycle: Lifecycle(
                maxBytes: 10,
                runInterval: Duration(days: 30),
              ),
            ),
          },
          defaultBucket: 'c',
        );
        await capped.open();
        addTearDown(capped.disposeWithBackends);
        final volume = await capped.volumes.create('big');
        await _engineWrites(volume, 'f', _bytes(1000));
        await capped.runLifecycle();
        expect(await capped.volumes.size('big'), 1000);
      });
    });
    group('the cache root refuses a volume', () {
      late Directory support;
      late Directory cache;

      setUp(() async {
        support = await makeTempDir('cellar_support_');
        cache = await makeTempDir('cellar_cache_');
      });
      tearDown(() async {
        await support.delete(recursive: true);
        await cache.delete(recursive: true);
      });

      Future<Cellar> openPlaced(BucketConfig thumbs) async {
        final cellar = Cellar(
          name: 'app',
          roots: StorageRoots(persistent: support.path, purgeable: cache.path),
          buckets: {'main': const BucketConfig(), 'thumbs': thumbs},
          defaultBucket: 'main',
        );
        await cellar.open();
        addTearDown(cellar.dispose);
        return cellar;
      }

      final inCache = BucketConfig(
        lifecycle: const Lifecycle.cache(maxBytes: 1024),
      );

      test('create in a bucket under the cache root throws, names the bucket, '
          'and leaves no folder and no record', () async {
        final cellar = await openPlaced(inCache);

        await expectLater(
          cellar.volumes.create('db/a', bucket: 'thumbs'),
          throwsA(
            isA<ArgumentError>().having(
              (error) => error.invalidValue,
              'invalidValue',
              'thumbs',
            ),
          ),
        );
        expect(await cellar.volumes.listKeys('', bucket: 'thumbs'), isEmpty);
        expect(
          cache
              .listSync(recursive: true)
              .where((entity) => entity.path.contains('volumes')),
          isEmpty,
          reason: 'no volumes folder was made under the cache root',
        );
      }, timeout: t(10));

      test('the same bucket outside the cache root makes the volume', () async {
        final cellar = await openPlaced(
          BucketConfig(
            lifecycle: const Lifecycle.cache(maxBytes: 1024, purgeable: false),
          ),
        );

        final volume = await cellar.volumes.create('db/a', bucket: 'thumbs');

        expect(volume, isA<VolumeDirectory>());
        expect(
          Directory((volume as VolumeDirectory).path).existsSync(),
          isTrue,
        );
        expect(await cellar.volumes.listKeys('', bucket: 'thumbs'), ['db/a']);
      }, timeout: t(10));

      test('a copy and a move into a bucket under the cache root throw and '
          'change nothing at the source', () async {
        final cellar = await openPlaced(inCache);
        final source = await cellar.volumes.create('src') as VolumeDirectory;

        await expectLater(
          cellar.volumes.copy('src', 'dst', toBucket: 'thumbs'),
          throwsA(isA<ArgumentError>()),
        );
        await expectLater(
          cellar.volumes.move('src', 'dst', toBucket: 'thumbs'),
          throwsA(isA<ArgumentError>()),
        );

        expect(await cellar.volumes.listKeys(''), ['src']);
        expect(await cellar.volumes.listKeys('', bucket: 'thumbs'), isEmpty);
        expect(Directory(source.path).existsSync(), isTrue);
      }, timeout: t(10));

      test(
        'a bucket move or prefix copy that would bring a volume into a bucket '
        'under the cache root refuses before any object moves',
        () async {
          final cellar = await openPlaced(inCache);
          await cellar.volumes.create('src');
          await cellar.write('o1', Uint8List.fromList([1]));

          await expectLater(
            cellar.moveBucket(fromBucket: 'main', toBucket: 'thumbs'),
            throwsA(isA<ArgumentError>()),
          );
          await expectLater(
            cellar.copyPrefix('', '', bucket: 'main', toBucket: 'thumbs'),
            throwsA(isA<ArgumentError>()),
          );

          expect(await cellar.listKeys(''), ['o1']);
          expect(await cellar.volumes.listKeys(''), ['src']);
          expect(await cellar.volumes.listKeys('', bucket: 'thumbs'), isEmpty);
        },
        timeout: t(10),
      );

      test(
        'keys, size and delete answer in a bucket under the cache root',
        () async {
          final cellar = await openPlaced(inCache);

          expect(await cellar.volumes.listKeys('', bucket: 'thumbs'), isEmpty);
          expect(await cellar.volumes.size('db/a', bucket: 'thumbs'), isNull);
          await cellar.volumes.delete('db/a', bucket: 'thumbs');
        },
        timeout: t(10),
      );

      test(
        'a cellar over a path it was given makes a volume in any bucket',
        () async {
          final folder = await makeTempDir('cellar_at_path_volumes_');
          addTearDown(() => folder.delete(recursive: true));
          final cellar = cellarAtPath(
            folder.path,
            name: 'app',
            buckets: {'main': const BucketConfig(), 'thumbs': inCache},
            defaultBucket: 'main',
          );
          await cellar.open();
          addTearDown(cellar.disposeWithBackends);

          final volume = await cellar.volumes.create('db/a', bucket: 'thumbs');

          expect(volume, isA<VolumeDirectory>());
        },
        timeout: t(10),
      );
    });
  });
}

/// A host of another substrate than the filesystem.
final class _OtherHost implements VolumeHost {
  @override
  Future<Volume> create(String key, {VolumeForm? form}) =>
      Future.value(const VolumeIndexedDb(key: 'k', databaseName: 'n'));

  @override
  Future<Set<VolumeForm>> forms() async => const {};

  @override
  Future<List<String>> keys(String prefix) async => const [];

  @override
  Future<int?> size(String key) async => null;

  @override
  Future<void> delete(String key) async {}

  @override
  Future<void> copyTo(String key, VolumeHost dest, String destKey) async {}

  @override
  Future<void> moveTo(String key, VolumeHost dest, String destKey) async {}
}

/// The volume host of a backend.
VolumeHost _hostOf(FileSystemBackend backend) => backend.capabilities.volumes!;

/// The base folder of the copy-net tests, in the style of the run.
String _copyNetBase(bool windowsStyle) =>
    windowsStyle ? r'C:\Users\x\store' : '/store';

/// The copy net on the volatile disk, in the style of the run.
void _registerCopyNet({required bool windowsStyle}) {
  final style = windowsStyle ? 'Windows style' : 'POSIX style';
  group('the copy net, $style', () {
    test('a file that changed during a copy fails it with VolumeInUseError '
        'and leaves no staging folder', () async {
      final base = _copyNetBase(windowsStyle);
      final disk = VolatileFileSystem(windowsStyle: windowsStyle);
      final backend = fileSystemBackendWithSeams(base, os: disk);
      final volume = await _hostOf(backend).create('db') as VolumeDirectory;
      await disk.writeFile('${volume.path}/data', _bytes(10));
      await disk.writeFile('${volume.path}/other', _bytes(10));
      disk.onCopyFile = (from, to) async {
        if (from.endsWith('/data')) {
          await disk.writeFile(from, _bytes(11));
        }
      };

      await expectLater(
        _hostOf(backend).copyTo('db', _hostOf(backend), 'copy'),
        throwsA(isA<VolumeInUseError>().having((e) => e.keys, 'keys', ['db'])),
      );

      expect(await _hostOf(backend).keys(''), ['db']);
      expect([
        await for (final e in disk.listFolder(
          '$base/.cellar/staging',
          recursive: false,
        ))
          e,
      ], isEmpty);
    });

    test('a copy of files that did not change commits', () async {
      final base = _copyNetBase(windowsStyle);
      final disk = VolatileFileSystem(windowsStyle: windowsStyle);
      final backend = fileSystemBackendWithSeams(base, os: disk);
      final volume = await _hostOf(backend).create('db') as VolumeDirectory;
      await disk.writeFile('${volume.path}/data', _bytes(10));
      await _hostOf(backend).copyTo('db', _hostOf(backend), 'copy');
      expect(await _hostOf(backend).size('copy'), 10);
    });
  });
}
