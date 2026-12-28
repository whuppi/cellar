// vm-only: runs on VolatileFileSystem, whose port file imports dart:io.
import 'dart:io' show FileSystemException;
import 'dart:typed_data';

import 'package:cellar/src/contract/durability.dart';
import 'package:test/test.dart';

import '../../harness/volatile_file_system.dart';

/// Eight bytes, so that its zero-filled state has the same length.
final Uint8List _body = Uint8List.fromList('new body'.codeUnits);
final Uint8List _zeros = Uint8List(8);

bool _same(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// What [path] holds in each crash state of [disk]; null where the name is
/// absent.
Future<List<Uint8List?>> _heldInStates(
  VolatileFileSystem disk,
  String path,
) async {
  final held = <Uint8List?>[];
  for (final state in disk.crashStates()) {
    held.add(await state.fileExists(path) ? await state.readFile(path) : null);
  }
  return held;
}

/// A disk with the folder `/d`, settled so that only the test's own writes
/// are pending.
Future<VolatileFileSystem> _folderDisk(FlushModel model) async {
  final disk = VolatileFileSystem(flushModel: model);
  await disk.createFolder('/d');
  disk.settle();
  return disk;
}

void registerVolatileFileSystemBattery() {
  for (final model in FlushModel.values) {
    group('the ${model.name} model', () {
      test(
        'an unflushed write can be zero-filled: the new size, zero bytes',
        () async {
          final disk = await _folderDisk(model);
          await disk.writeFile('/d/a', _body);
          final held = await _heldInStates(disk, '/d/a');
          expect(held.any((h) => h != null && _same(h, _zeros)), isTrue);
        },
      );

      test('a rename of an unflushed temp can be zero-filled', () async {
        final disk = await _folderDisk(model);
        await disk.writeFile('/d/t', _body);
        await disk.renameOver('/d/t', '/d/a');
        final held = await _heldInStates(disk, '/d/a');
        expect(held.any((h) => h != null && _same(h, _zeros)), isTrue);
      });

      test(
        'a rename after a flush of its temp keeps the bytes whole',
        () async {
          final disk = await _folderDisk(model);
          await disk.writeFile('/d/t', _body);
          await disk.flush(
            files: const ['/d/t'],
            folders: const [],
            level: Durability.relaxed,
          );
          await disk.renameOver('/d/t', '/d/a');
          await disk.flush(
            files: const [],
            folders: const ['/d'],
            level: Durability.relaxed,
          );
          final held = (await _heldInStates(
            disk,
            '/d/a',
          )).whereType<Uint8List>().toList();
          expect(held, isNotEmpty);
          expect(
            held.every((h) => _same(h, _body)),
            isTrue,
            reason:
                'a crash state holds bytes that are not the whole new object',
          );
        },
      );

      test(
        'a folder flush makes the name durable only under the durable model',
        () async {
          final disk = await _folderDisk(model);
          await disk.writeFile('/d/a', _body);
          await disk.flush(
            files: const [],
            folders: const ['/d'],
            level: Durability.relaxed,
          );
          final held = await _heldInStates(disk, '/d/a');
          expect(held.any((h) => h == null), model == FlushModel.barrier);
        },
      );
    });
  }

  for (final full in [true, false]) {
    test('a folder made and then moved to another folder has one name once '
        'both are flushed ${full ? 'in full' : 'and durable'}', () async {
      final disk = VolatileFileSystem(
        flushModel: full ? FlushModel.barrier : FlushModel.durable,
      );
      await disk.createFolder('/to');
      await disk.createFolder('/from');
      disk.settle();
      await disk.createFolder('/from/x');
      await disk.writeFile('/from/x/file', _body);
      await disk.renameFolder('/from/x', '/to/y');

      for (final folder in ['/to', '/from']) {
        await disk.flush(
          files: const [],
          folders: [folder],
          level: Durability.relaxed,
        );
      }
      if (full) {
        await disk.flush(
          files: const [],
          folders: const ['/to'],
          level: Durability.strict,
        );
      }

      expect(await disk.folderExists('/to/y'), isTrue);
      expect(await disk.folderExists('/from/x'), isFalse);
    });
  }

  group('the walk of the name changes', () {
    /// Two devices, `/a` and `/b`, each with three files and `/a` with two
    /// folders.
    Future<VolatileFileSystem> twoDevices() async {
      final disk = VolatileFileSystem(flushModel: FlushModel.barrier);
      await disk.createFolder('/a/x');
      await disk.createFolder('/a/moved');
      await disk.mount('/b');
      for (final path in ['/a/1', '/a/2', '/a/x/3', '/b/1', '/b/2', '/b/3']) {
        await disk.writeFile(path, Uint8List.fromList(path.codeUnits));
      }
      disk.settle();
      return disk;
    }

    /// Every name a disk holds, with the bytes of the files.
    Future<String> contents(VolatileFileSystem disk) async => ([
      await for (final entry in disk.listFolder('/', recursive: true))
        entry.isFile
            ? '${entry.path}=${await disk.readFile(entry.path)}'
            : entry.path,
    ]..sort()).join('|');

    Future<void> flush(
      VolatileFileSystem disk,
      List<String> folders, {
      Durability level = Durability.relaxed,
    }) => disk.flush(files: const [], folders: folders, level: level);

    final acts = <String, Future<void> Function(VolatileFileSystem disk)>{
      'no flush at all': (disk) async {
        await disk.renameOver('/a/1', '/a/4');
        await disk.deleteFile('/a/2');
        await disk.deleteFile('/b/1');
      },
      'flushes on one device alone': (disk) async {
        await disk.renameOver('/a/1', '/a/4');
        await flush(disk, ['/a']);
        await disk.renameOver('/a/x/3', '/a/3');
        await disk.deleteFile('/b/1');
        await flush(disk, ['/a', '/a/x']);
        await disk.deleteFile('/a/2');
        await disk.deleteFile('/b/2');
      },
      'renames of files and folders between folders, on two devices':
          (disk) async {
            await disk.renameOver('/a/x/3', '/a/3');
            await flush(disk, ['/a/x']);
            await disk.renameFolder('/a/moved', '/a/x/moved');
            await disk.deleteFile('/b/1');
            await flush(disk, ['/a', '/b']);
            await disk.deleteFile('/a/3');
            await disk.renameOver('/b/2', '/b/4');
            await disk.deleteFile('/b/3');
          },
      'a full flush in the middle': (disk) async {
        await disk.renameOver('/a/1', '/a/4');
        await disk.deleteFile('/b/1');
        await flush(disk, ['/a'], level: Durability.strict);
        await disk.deleteFile('/a/2');
        await flush(disk, ['/a']);
        await disk.deleteFile('/a/4');
        await disk.deleteFile('/b/2');
      },
    };
    for (final MapEntry(key: name, value: act) in acts.entries) {
      test('visits the states that trying every subset finds, each once: '
          '$name', () async {
        final disk = await twoDevices();
        await act(disk);

        final changes = disk.nameChanges(relevant: (_) => true);
        final walked = [
          for (final state in changes.states) await contents(state),
        ]..sort();
        // `crashStates` tries every subset. No file has pending bytes here, so
        // its states differ by their names alone.
        final tried = [
          for (final state in disk.crashStates()) await contents(state),
        ]..sort();

        expect(walked, tried);
        final subsets = 1 << changes.count;
        expect(walked.length, inInclusiveRange(2, subsets));
        if (name != 'no flush at all') {
          expect(walked.length, lessThan(subsets), reason: 'nothing forbidden');
        }
      });
    }
  });

  group('the barrier model', () {
    /// Whether a crash state of [disk] holds [later] and not [earlier].
    Future<bool> outOfOrder(
      VolatileFileSystem disk, {
      required String earlier,
      required String later,
    }) async {
      for (final state in [...disk.crashStates(), ...disk.oneOffStates()]) {
        if (await state.fileExists(later) && !await state.fileExists(earlier)) {
          return true;
        }
      }
      return false;
    }

    test('a rename after a folder flush never survives without the one before '
        'it, and may without that flush', () async {
      for (final flushed in [true, false]) {
        final disk = await _folderDisk(FlushModel.barrier);
        await disk.createFolder('/e');
        await disk.writeFile('/d/t1', _body);
        await disk.writeFile('/e/t2', _body);
        disk.settle();
        await disk.renameOver('/d/t1', '/d/a');
        if (flushed) {
          await disk.flush(
            files: const [],
            folders: const ['/d'],
            level: Durability.relaxed,
          );
        }
        await disk.renameOver('/e/t2', '/e/b');
        expect(
          await outOfOrder(disk, earlier: '/d/a', later: '/e/b'),
          !flushed,
          reason: 'flushed: $flushed',
        );
      }
    });

    test('a change on another device is not ordered by the barrier, and a full '
        'flush makes its own device durable', () async {
      for (final full in [false, true]) {
        final disk = await _folderDisk(FlushModel.barrier);
        await disk.mount('/m');
        await disk.writeFile('/d/t1', _body);
        await disk.writeFile('/m/t2', _body);
        disk.settle();
        await disk.renameOver('/d/t1', '/d/a');
        await disk.flush(
          files: const [],
          folders: const ['/d'],
          level: full ? Durability.strict : Durability.relaxed,
        );
        await disk.renameOver('/m/t2', '/m/b');
        expect(
          await outOfOrder(disk, earlier: '/d/a', later: '/m/b'),
          !full,
          reason: 'full: $full',
        );
      }
    });

    test(
      'a barrier covers a folder flushed by an earlier call, and a flush that '
      'failed orders nothing',
      () async {
        for (final fails in [false, true]) {
          final disk = await _folderDisk(FlushModel.barrier);
          await disk.writeFile('/d/t1', _body);
          await disk.writeFile('/d/t2', _body);
          disk.settle();
          await disk.renameOver('/d/t1', '/d/a');
          if (fails) {
            disk.throwAt(1, const FileSystemException('flush failed'));
          }
          final flush = disk.flush(
            files: const [],
            folders: const ['/d'],
            level: Durability.relaxed,
          );
          if (fails) {
            await expectLater(flush, throwsA(isA<FileSystemException>()));
          } else {
            await flush;
            final process = disk.killed();
            await process.renameOver('/d/t2', '/d/b');
            expect(
              await outOfOrder(process, earlier: '/d/a', later: '/d/b'),
              isFalse,
              reason: 'the order holds after the process is killed',
            );
          }
          await disk.renameOver('/d/t2', '/d/b');
          expect(await outOfOrder(disk, earlier: '/d/a', later: '/d/b'), fails);
        }
      },
    );

    test('nothing is renamed between two devices', () async {
      final disk = await _folderDisk(FlushModel.barrier);
      await disk.mount('/m');
      await disk.writeFile('/d/a', _body);
      await expectLater(
        disk.renameOver('/d/a', '/m/a'),
        throwsA(
          isA<FileSystemException>().having(
            disk.isCrossDevice,
            'isCrossDevice',
            isTrue,
          ),
        ),
      );
    });

    test('a flush at strict is a full one: names and bytes are durable, and a '
        'relaxed one leaves the names pending', () async {
      for (final level in Durability.values) {
        final disk = VolatileFileSystem(flushModel: FlushModel.barrier);
        await disk.createFolder('/d');
        disk.settle();
        await disk.writeFile('/d/a', Uint8List.fromList([1, 2, 3, 4]));
        await disk.flush(files: ['/d/a'], folders: ['/d'], level: level);
        final whole = [
          for (final state in disk.crashStates())
            if ((await state.statFile('/d/a'))?.size == 4) state,
        ];
        expect(
          whole.length == disk.crashStates().length,
          level == Durability.strict,
          reason: level.name,
        );
      }
    });

    test('a full flush cut between two folders never keeps a rename without '
        'the bytes a barrier ordered before it', () async {
      final disk = await _folderDisk(FlushModel.barrier);
      await disk.writeFile('/d/t', _body);
      await disk.flushFile('/d/t');
      await disk.renameOver('/d/t', '/d/a');
      disk.failAt(2);
      await expectLater(
        disk.flush(
          files: const [],
          folders: const ['/d', '/'],
          level: Durability.strict,
        ),
        throwsA(isA<SimulatedCrash>()),
      );

      final held = await _heldInStates(disk, '/d/a');
      expect(held.whereType<Uint8List>(), isNotEmpty);
      expect(held.whereType<Uint8List>(), everyElement(_body));
      expect(held, contains(isNull), reason: 'nothing reached the media yet');
    });

    test('a flush makes no byte durable: a state keeps the name and loses the bytes', () async {
      final disk = await _folderDisk(FlushModel.barrier);
      await disk.writeFile('/d/a', _body);
      await disk.flushFile('/d/a');
      final held = await _heldInStates(disk, '/d/a');
      expect(held.any((h) => h != null && h.isEmpty), isTrue);
      expect(held.any((h) => h != null && _same(h, _body)), isTrue);
      expect(held.any((h) => h != null && _same(h, _zeros)), isFalse);
    });

    test(
      'a flushed file is never zero-filled, even when its name is kept',
      () async {
        final disk = await _folderDisk(FlushModel.barrier);
        await disk.writeFile('/d/a', _body);
        await disk.flushFile('/d/a');
        await disk.flush(
          files: const [],
          folders: const ['/d'],
          level: Durability.relaxed,
        );
        final held = await _heldInStates(disk, '/d/a');
        expect(held.any((h) => h != null && _same(h, _zeros)), isFalse);
      },
    );

    test('a barrier flush that a fault fails is dropped: the next flush does nothing', () async {
      final disk = await _folderDisk(FlushModel.barrier);
      await disk.writeFile('/d/t', _body);
      disk.throwAt(1, FileSystemException('Input/output error', '/d/t'));
      await expectLater(
        disk.flushFile('/d/t'),
        throwsA(isA<FileSystemException>()),
      );
      await disk.flushFile('/d/t');
      await disk.renameOver('/d/t', '/d/a');
      await disk.flush(
        files: const [],
        folders: const ['/d'],
        level: Durability.relaxed,
      );
      final held = await _heldInStates(disk, '/d/a');
      expect(held.any((h) => h != null && _same(h, _zeros)), isTrue);
    });
  });

  for (final model in FlushModel.values) {
    group('a commit over an older object under the ${model.name} model', () {
      test(
        'that flushes its temp keeps the old or the new object whole',
        () async {
          final disk = await _overOld(model, flushTemp: true);
          expect(await _notWhole(disk, '/d/a'), isEmpty);
        },
      );

      test('that skips the flush of its temp leaves the zero-filled object in a '
          'crash state', () async {
        final disk = await _overOld(model, flushTemp: false);
        final bad = await _notWhole(disk, '/d/a');
        expect(
          bad,
          isNotEmpty,
          reason: 'the skipped flush must leave a state that is not whole',
        );
        expect(
          bad.any(_zeroFilled),
          isTrue,
          reason:
              'no crash state answers the new size with zero bytes; the '
              'states that are not whole answer '
              '${[for (final a in bad) '${a.size} bytes, ${a.body.length} read']}',
        );
      });
    });
  }
}

final Uint8List _old = Uint8List.fromList(
  'old body, longer than the new'.codeUnits,
);

/// The test-only commit: `/d/a` holds the old object, then the new one is
/// written to a temp, optionally flushed, renamed over the key, and the folder
/// is flushed. The port's own commit is not run here.
Future<VolatileFileSystem> _overOld(
  FlushModel model, {
  required bool flushTemp,
}) async {
  final disk = await _folderDisk(model);
  await disk.writeFile('/d/a', _old);
  disk.settle();
  await disk.writeFile('/d/t', _body);
  if (flushTemp) {
    await disk.flush(
      files: const ['/d/t'],
      folders: const [],
      level: Durability.relaxed,
    );
  }
  await disk.renameOver('/d/t', '/d/a');
  await disk.flush(
    files: const [],
    folders: const ['/d'],
    level: Durability.relaxed,
  );
  return disk;
}

/// What one crash state answers for a name: the head's size and the read's
/// bytes.
typedef _Answer = ({int size, Uint8List body});

/// Every crash state of [disk] in which [path] exists and does not hold the
/// old object or the new one, whole: each with what the state answers.
Future<List<_Answer>> _notWhole(VolatileFileSystem disk, String path) async {
  final bad = <_Answer>[];
  for (final state in disk.crashStates()) {
    if (!await state.fileExists(path)) continue;
    final size = (await state.statFile(path))!.size;
    final body = await state.readFile(path);
    if (!_same(body, _old) && !_same(body, _body)) {
      bad.add((size: size, body: body));
    }
  }
  return bad;
}

/// The zero-filled object: the new size, every byte zero.
bool _zeroFilled(_Answer answer) =>
    answer.size == _body.length &&
    answer.body.length == _body.length &&
    answer.body.every((byte) => byte == 0);
