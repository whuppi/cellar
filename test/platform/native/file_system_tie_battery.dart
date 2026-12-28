// Laws for a body that ties the body it replaces by size and time. The sidecar
// of a commit names both generations, so a tie would let `resolve` give the new
// rev to the old bytes. The writer moves the new body's time off the old one,
// or fails when the filesystem will not keep another time; a weak etag is read
// from one moment of the body.

import 'dart:typed_data';

import 'package:cellar/backend.dart' show PreconditionFailedError, WriteOptions;
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:test/test.dart';

import '../../harness/hold.dart';
import '../../harness/timeouts.dart';
import '../../harness/volatile_file_system.dart';

final DateTime _fixed = DateTime.utc(2030, 1, 1, 0, 0, 0, 123, 456);

Uint8List _text(String s) => Uint8List.fromList(s.codeUnits);

bool _bodyRename(String from, String to) =>
    from.contains(FileSystemBackend.writeTempSuffix) &&
    !to.endsWith('.meta.json');

/// A disk whose clock is frozen, so two writes of one size tie by time, and
/// which holds the next rename of a body.
final class _FrozenDisk extends VolatileFileSystem {
  _FrozenDisk() : super(now: () => _fixed);

  Hold? _hold;

  /// The path of the next rename the hold waits for, or null for the next
  /// rename of a body.
  String? _holdTo;

  Hold holdNextBodyRename() => _hold = Hold();

  /// Holds the next rename onto [path], which is a move's body rename.
  Hold holdNextRenameOnto(String path) {
    _holdTo = path;
    return _hold = Hold();
  }

  @override
  Future<void> renameOver(String fromPath, String toPath) async {
    final hold = _hold;
    final due = _holdTo == null
        ? _bodyRename(fromPath, toPath)
        : toPath == _holdTo;
    if (hold != null && due) {
      _hold = null;
      _holdTo = null;
      await hold.arrive();
    }
    await super.renameOver(fromPath, toPath);
  }
}

/// A frozen disk that keeps no modification time: every setModified is dropped.
final class _NoTimeDisk extends VolatileFileSystem {
  _NoTimeDisk() : super(now: () => _fixed);

  @override
  Future<void> setModified(String path, DateTime time) async {}
}

/// A frozen disk that, once armed, replaces the object at [racePath] with
/// [raceWith] right after the first stat of that path returns.
final class _RacingDisk extends VolatileFileSystem {
  _RacingDisk() : super(now: () => _fixed);

  String? racePath;
  Uint8List? raceWith;

  @override
  Future<FileFacts?> statFile(String path) async {
    final facts = await super.statFile(path);
    final bytes = raceWith;
    if (bytes != null && path == racePath) {
      raceWith = null;
      await writeFile(path, bytes);
    }
    return facts;
  }
}

/// A disk that holds the next read of a sidecar, once armed, so a listing is
/// held between the stat of its body and the read of its sidecar.
final class _SidecarSeamDisk extends VolatileFileSystem {
  Hold? _hold;

  Hold holdNextSidecarRead() => _hold = Hold();

  @override
  Future<Uint8List> readFilePrefix(String path, {required int max}) async {
    final hold = _hold;
    if (hold != null && path.endsWith('.meta.json')) {
      _hold = null;
      await hold.arrive();
    }
    return super.readFilePrefix(path, max: max);
  }
}

void registerFileSystemTieTests() {
  group('a body tied with the body it replaces by size and time', () {
    Future<void> heldReplaceKeepsOldEtag(Uint8List second) async {
      final disk = _FrozenDisk();
      final fs = fileSystemBackendWithSeams('/s', os: disk);
      await fs.write('k', _text('aaaa'));
      final before = (await fs.head('k'))!.etag;
      final held = disk.holdNextBodyRename();
      final writing = fs.write('k', second);
      await held.reached;
      expect(
        (await fs.head('k'))!.etag,
        before,
        reason: 'the old bytes are still in place',
      );
      held.release();
      await writing;
      expect((await fs.head('k'))!.etag, isNot(before));
      expect(await fs.read('k'), orderedEquals(second));
    }

    test(
      'law 1: a same-size replace under a frozen clock, stopped between the '
      'sidecar and the body rename, keeps the old etag',
      () => heldReplaceKeepsOldEtag(_text('bbbb')),
      timeout: t(10),
    );

    test(
      'law 2: the same with identical bytes keeps the old etag',
      () => heldReplaceKeepsOldEtag(_text('aaaa')),
      timeout: t(10),
    );

    test('law 3: a disk that keeps no time fails the write with a named error, '
        'and the old object is intact', () async {
      final disk = _NoTimeDisk();
      final fs = fileSystemBackendWithSeams('/s', os: disk);
      await fs.write('k', _text('aaaa'));
      final before = (await fs.head('k'))!.etag;
      await expectLater(
        fs.write('k', _text('bbbb')),
        throwsA(
          predicate(
            (Object e) => e.toString().contains(
              'cannot record distinct modification times',
            ),
          ),
        ),
      );
      expect((await fs.head('k'))!.etag, before);
      expect(await fs.read('k'), orderedEquals(_text('aaaa')));
    }, timeout: t(10));

    test('law 4: a weak etag whose body is replaced between its first stat and '
        'its sidecar read names the body head returns', () async {
      final disk = _RacingDisk();
      final fs = fileSystemBackendWithSeams('/s', os: disk);
      await fs.write('k', _text('aaaa'));
      await disk.deleteFile('/s/k.meta.json');
      final before = (await fs.head('k'))!.etag;
      disk
        ..racePath = '/s/k'
        ..raceWith = _text('bbbbbb');
      final raced = (await fs.head('k'))!.etag;
      final settled = (await fs.head('k'))!.etag;
      expect(raced, settled);
      expect(raced, isNot(before));
    }, timeout: t(10));

    Future<void> heldMoveKeepsOldEtag(Uint8List moved) async {
      final disk = _FrozenDisk();
      final fs = fileSystemBackendWithSeams('/s', os: disk);
      await fs.write('k', _text('aaaa'));
      await fs.write('src', moved);
      final before = (await fs.head('k'))!.etag;
      final held = disk.holdNextRenameOnto('/s/k');
      final moving = fs.capabilities.mover!.move('src', 'k');
      await held.reached;
      expect(
        (await fs.head('k'))!.etag,
        before,
        reason: 'the old bytes are still in place',
      );
      held.release();
      await moving;
      expect((await fs.head('k'))!.etag, isNot(before));
      expect(await fs.read('k'), orderedEquals(moved));
    }

    test(
      'law 5: a move over a same-size, same-time object, stopped between the '
      'sidecar and the body rename, keeps the old etag',
      () => heldMoveKeepsOldEtag(_text('bbbb')),
      timeout: t(10),
    );

    test(
      'law 6: the same move with identical bytes keeps the old etag',
      () => heldMoveKeepsOldEtag(_text('aaaa')),
      timeout: t(10),
    );

    test(
      'law 9: a body replaced while a page is listed, between its stat and '
      'its sidecar read, is refused by ifMatch with the listed etag',
      () async {
        final disk = _SidecarSeamDisk();
        final fs = fileSystemBackendWithSeams('/s', os: disk);
        await fs.write('k', _text('aaaa'), WriteOptions(contentType: 'a/a'));
        final held = disk.holdNextSidecarRead();
        final listing = fs.listPage('', limit: 10, withInfo: true);
        await held.reached;
        await fs.write('k', _text('bbbbbb'), WriteOptions(contentType: 'b/b'));
        held.release();
        final listed = (await listing).entries.single.info!.etag;
        expect((await fs.head('k'))!.etag, isNot(listed));
        await expectLater(
          fs.delete('k', ifMatch: listed),
          throwsA(isA<PreconditionFailedError>()),
        );
        expect(await fs.read('k'), orderedEquals(_text('bbbbbb')));
      },
      timeout: t(10),
    );

    test(
      'law 7: a move over a same-size, same-time object on a disk that keeps '
      'no time fails with the named error, and both objects are intact',
      () async {
        final disk = _NoTimeDisk();
        final fs = fileSystemBackendWithSeams('/s', os: disk);
        await fs.write('k', _text('aaaa'));
        await fs.write('src', _text('bbbb'));
        final before = (await fs.head('k'))!.etag;
        await expectLater(
          fs.capabilities.mover!.move('src', 'k'),
          throwsA(
            predicate(
              (Object e) => e.toString().contains(
                'cannot record distinct modification times',
              ),
            ),
          ),
        );
        expect((await fs.head('k'))!.etag, before);
        expect(await fs.read('k'), orderedEquals(_text('aaaa')));
        expect(await fs.read('src'), orderedEquals(_text('bbbb')));
      },
      timeout: t(10),
    );
  });
}
