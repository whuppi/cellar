/// Where a bucket opens when the application's settings name another root than
/// the one that holds its folder. Real folders: the store of an earlier release
/// is laid out by hand, as 1.0.0 wrote it.
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:cellar/cellar.dart';
import 'package:cellar/src/backends/file_system/os/current_file_system_os.dart';
import 'package:test/test.dart';

import '../../harness/backup_model_os.dart';
import '../../harness/temp_dir.dart';

Uint8List _bytes(String text) => Uint8List.fromList(text.codeUnits);

const _old = {'one': 'first', 'photos/IMG_1.JPG': 'second'};

/// The bucket [folder] as 1.0.0 left it: each body under the key's own name,
/// and beside one of them the metadata file 1.0.0 wrote.
void _layOldBucket(String folder) {
  for (final MapEntry(:key, :value) in _old.entries) {
    File('$folder/$key')
      ..parent.createSync(recursive: true)
      ..writeAsStringSync(value);
  }
  File('$folder/one.meta.json')
      .writeAsStringSync('{"contentType":"text/plain","metadata":{"a":"b"}}');
}

void registerBucketPlaceTests() {
  group('the place of a bucket', () {
    late String base;
    late List<String> notices;
    late Set<String?> noticeBuckets;

    setUp(() async {
      final folder = await makeTempDir('cellar_place_');
      addTearDown(() => folder.delete(recursive: true));
      base = folder.path;
      notices = [];
      noticeBuckets = {};
    });

    StorageRoots roots({bool noBackup = false}) => StorageRoots(
      persistent: '$base/p',
      purgeable: '$base/c',
      noBackup: noBackup ? '$base/n' : null,
    );

    Future<Cellar> opened(
      StorageRoots roots, {
      bool purgeable = false,
      bool excludeFromBackup = true,
      String bucket = 'main',
    }) async {
      final cellar = Cellar(
        name: 'app',
        roots: roots,
        defaultBucket: bucket,
        buckets: {
          bucket: BucketConfig(
            excludeFromBackup: excludeFromBackup,
            lifecycle: purgeable
                ? const Lifecycle.cache(maxBytes: 1 << 20)
                : null,
          ),
        },
        onNotice: (notice) {
          notices.add(notice.message);
          noticeBuckets.add(notice.bucket);
        },
      );
      await cellar.open();
      addTearDown(cellar.dispose);
      return cellar;
    }

    String folder(String root, [String bucket = 'main']) =>
        '$base/$root/app/$bucket';

    bool holds(String root, [String bucket = 'main']) =>
        Directory(folder(root, bucket)).existsSync();

    /// The path of [folder] as a notice writes it.
    String shown(String root, [String bucket = 'main']) => currentFileSystemOs()
        .systemPath(currentFileSystemOs().baseOf(folder(root, bucket)));

    /// The notices about where a bucket is, without those about the backup or
    /// the locks of the system the test runs on.
    List<String> placeNotices() => [
      for (final notice in notices)
        if (notice.startsWith('cellar: the bucket "')) notice,
    ];

    Future<void> seed(
      String key, {
      bool purgeable = false,
      bool noBackup = false,
    }) async {
      final cellar = await opened(
        roots(noBackup: noBackup),
        purgeable: purgeable,
      );
      await cellar.write(key, _bytes(key));
      await cellar.dispose();
      notices.clear();
    }

    for (final system in [BackupSystem.apple, BackupSystem.android]) {
      test('a bucket of 1.0.0 under persistent opens there with every object '
          'when noBackup is added (${system.name})', () async {
        _layOldBucket(folder('p'));
        final os = BackupModelOs(system, noBackupPlaces: {folder('n')});

        await withFileSystemOs(os, () async {
          final cellar = await opened(roots(noBackup: true));
          for (final MapEntry(:key, :value) in _old.entries) {
            expect(await cellar.read(key), _bytes(value));
          }
          expect((await cellar.head('one'))!.contentType, 'text/plain');
          await cellar.write('new', _bytes('new'));
          await cellar.dispose();
        });

        expect(holds('p'), isTrue);
        expect(Directory('$base/n').existsSync(), isFalse);
        expect(File('${folder('p')}/new').existsSync(), isTrue);
        final told = placeNotices();
        expect(told, hasLength(1), reason: '$notices');
        expect(told.single, contains(shown('p')));
        expect(told.single, contains(shown('n')));
        // The backup's own notice too, which the backend tells.
        expect(noticeBuckets, {'main'});
        // Apple's exclusion works on any folder, so the backend was asked for
        // it; Android has none, and the notice above is all there is.
        expect(os.wouldBackUp(folder('p')), system == BackupSystem.android);
      });
    }

    test(
      'a bucket under its plain folder name opens in its own root',
      () async {
        final plain = Directory(folder('p', 'con'));
        try {
          plain.createSync(recursive: true);
        } on FileSystemException {
          markTestSkipped('this system has no folder named con');
          return;
        }
        // A system that maps the name to a device answers without a folder.
        if (!plain.existsSync()) {
          markTestSkipped('this system has no folder named con');
          return;
        }
        _layOldBucket(plain.path);

        final cellar = await opened(roots(noBackup: true), bucket: 'con');

        expect(await cellar.read('one'), _bytes('first'));
        expect(holds('p', '!!con'), isTrue);
        expect(Directory('$base/n').existsSync(), isFalse);
        expect(placeNotices(), hasLength(1));
        expect(placeNotices().single, contains(shown('p', '!!con')));
      },
    );

    test('an instance without noBackup and one with it share the '
        'bucket', () async {
      final without = await opened(roots());
      await without.write('a', _bytes('a'));
      final with_ = await opened(roots(noBackup: true));

      expect(await with_.read('a'), _bytes('a'));
      await with_.write('b', _bytes('b'));
      expect(await without.read('b'), _bytes('b'));
      await without.write('c', _bytes('c'));
      expect(await with_.read('c'), _bytes('c'));
      await without.dispose();
      await with_.dispose();

      expect(Directory('$base/n').existsSync(), isFalse);
      final again = await opened(roots());
      for (final key in ['a', 'b', 'c']) {
        expect(await again.read(key), _bytes(key));
      }
    });

    test('a new bucket is made under noBackup, with no notice', () async {
      final cellar = await opened(roots(noBackup: true));
      await cellar.write('k', _bytes('v'));

      expect(holds('n'), isTrue);
      expect(Directory('$base/p').existsSync(), isFalse);
      expect(Directory(folder('c')).existsSync(), isFalse);
      expect(placeNotices(), isEmpty);
    });

    test('a folder the application moved to noBackup is opened there, with no '
        'notice', () async {
      _layOldBucket(folder('p'));
      Directory('$base/n/app').createSync(recursive: true);
      Directory(folder('p')).renameSync(folder('n'));

      final cellar = await opened(roots(noBackup: true));

      expect(await cellar.read('one'), _bytes('first'));
      expect(holds('p'), isFalse);
      expect(placeNotices(), isEmpty);
    });

    test('with folders under persistent and purgeable, noBackup opens the '
        'persistent one and names the other', () async {
      await seed('lasting');
      await seed('cached', purgeable: true);

      final cellar = await opened(roots(noBackup: true));

      expect(await cellar.exists('lasting'), isTrue);
      expect(await cellar.exists('cached'), isFalse);
      expect(Directory('$base/n').existsSync(), isFalse);
      expect(placeNotices(), hasLength(2));
      expect(placeNotices().where((n) => n.contains(shown('n'))), hasLength(1));
      expect(placeNotices().where((n) => n.contains(shown('c'))), hasLength(1));
    });

    test('with folders under noBackup and persistent, the noBackup one is '
        'opened and the other named', () async {
      await seed('kept', noBackup: true);
      _layOldBucket(folder('p'));

      final cellar = await opened(roots(noBackup: true));

      expect(await cellar.exists('kept'), isTrue);
      expect(await cellar.exists('one'), isFalse);
      expect(placeNotices(), hasLength(1));
      expect(placeNotices().single, contains(shown('p')));
      expect(File('${folder('p')}/one').existsSync(), isTrue);
    });

    for (final purgeable in [true, false]) {
      test('purgeable changed to $purgeable opens the root it names and tells '
          'of the folder left behind', () async {
        await seed('k', purgeable: !purgeable);
        final (now, before) = purgeable ? ('c', 'p') : ('p', 'c');

        final cellar = await opened(roots(), purgeable: purgeable);

        expect(await cellar.exists('k'), isFalse);
        await cellar.write('k2', _bytes('v'));
        expect(holds(now), isTrue);
        expect(File('${folder(before)}/k').existsSync(), isTrue);
        expect(placeNotices(), hasLength(1));
        expect(placeNotices().single, contains(shown(before)));
      });
    }

    test('two roots that are one folder are one place', () async {
      _layOldBucket(folder('p'));

      final cellar = await opened(
        StorageRoots(
          persistent: '$base/p',
          purgeable: '$base/./p/',
          noBackup: '$base//p',
        ),
      );

      expect(await cellar.read('one'), _bytes('first'));
      expect(placeNotices(), isEmpty);
    });

    test('a notice that throws does not fail the open', () async {
      _layOldBucket(folder('p'));
      final cellar = Cellar(
        name: 'app',
        roots: roots(noBackup: true),
        buckets: const {'main': BucketConfig(excludeFromBackup: true)},
        defaultBucket: 'main',
        onNotice: (notice) {
          if (notice.message.startsWith('cellar: the bucket "')) {
            throw _Thrown();
          }
        },
      );
      addTearDown(cellar.dispose);
      final uncaught = <Object>[];
      final read = Completer<Uint8List>();

      runZonedGuarded(() {
        read.complete(cellar.open().then((_) => cellar.read('one')));
      }, (error, _) => uncaught.add(error));

      expect(await read.future, _bytes('first'));
      expect(uncaught, [isA<_Thrown>()]);
    });
  });
}

final class _Thrown implements Exception {}
