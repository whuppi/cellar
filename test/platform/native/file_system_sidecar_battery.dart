/// A key's content type and metadata always belong to the bytes under it.
///
/// Every write path runs over every prior state of its key, and `head`,
/// `list` and `read` are checked over every disk state a crash can leave
/// (`forEveryCrashState`): the object as it was before the call, or the
/// object as it is after it, each whole, bytes and metadata together.
/// Never new bytes under old metadata, never torn metadata, never the
/// metadata of a body that is gone. After the call returned, only the new
/// object is allowed.
///
/// Every such case runs twice: on a disk whose flush is durable, as at
/// `relaxed` on Linux and Android, and at `relaxed` on a disk whose flush is a
/// barrier, as on Apple systems. There a returned call may have left the old
/// object.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';
import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/contract/durability.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/write_options.dart';
import 'package:cellar/src/testing/kit/list_all.dart';
import 'package:test/test.dart';

import '../../harness/kill_points.dart';
import '../../harness/timeouts.dart';
import '../../harness/volatile_file_system.dart';

Uint8List bytes(String text) => Uint8List.fromList(text.codeUnits);

final oldBody = bytes('old body, longer than the new one');
final newBody = bytes('new body');
const oldType = 'image/png';
const oldMeta = {'a': 'b'};
const newType = 'text/plain';
const newMeta = {'c': 'd'};
const srcType = 'audio/ogg';
const srcMeta = {'e': 'f'};

/// What a key holds: its bytes with the content type and metadata `head`
/// reports for them.
final class Stored {
  const Stored(this.body, this.contentType, this.metadata);

  final Uint8List body;
  final String? contentType;
  final Map<String, String> metadata;

  bool matches(Stored? other) =>
      other != null &&
      _sameBytes(body, other.body) &&
      contentType == other.contentType &&
      _sameMap(metadata, other.metadata);

  @override
  String toString() =>
      '${body.length} bytes "${String.fromCharCodes(body)}", '
      'contentType $contentType, metadata $metadata';
}

bool _sameBytes(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

bool _sameMap(Map<String, String> a, Map<String, String> b) =>
    a.length == b.length && a.entries.every((e) => b[e.key] == e.value);

bool _same(Stored? a, Stored? b) =>
    a == null || b == null ? a == b : a.matches(b);

String _describe(Stored? stored) => stored == null ? 'nothing' : '$stored';

/// What [key] holds in [fresh], from `head` and `read`; `list` must say the
/// same.
Future<Stored?> held(FileSystemBackend fresh, String key) async {
  final info = await fresh.head(key);
  final listed = [
    for (final entry in await fresh.list(''))
      if (entry.key == key) entry,
  ];
  if (info == null) {
    expect(listed, isEmpty, reason: 'list shows $key, which head does not');
    return null;
  }
  expect(listed, hasLength(1), reason: 'list does not show $key once');
  expect(listed.single.size, info.size, reason: 'list and head differ');
  expect(listed.single.contentType, info.contentType);
  expect(listed.single.metadata, info.metadata);
  final body = await fresh.read(key);
  expect(info.size, body.length, reason: 'head size is not the bytes read');
  return Stored(body, info.contentType, info.metadata);
}

/// [key] holds [old] or [next] whole, and [next] once the call returned.
Future<void> expectOldOrNew(
  FileSystemBackend fresh,
  String key, {
  required Stored? old,
  required Stored? next,
  required bool returned,
}) async {
  final got = await held(fresh, key);
  if (returned) {
    expect(
      _same(got, next),
      isTrue,
      reason:
          'the call returned, and $key holds ${_describe(got)} '
          'instead of ${_describe(next)}',
    );
    return;
  }
  expect(
    _same(got, old) || _same(got, next),
    isTrue,
    reason:
        '$key holds ${_describe(got)}, which is neither the old object '
        '(${_describe(old)}) nor the new one (${_describe(next)})',
  );
}

/// A sidecar as 1.0.0 wrote it: the two fields and nothing else.
Future<void> writeLegacySidecar(VolatileFileSystem disk, String key) =>
    disk.writeFile(
      '/store/$key.meta.json',
      Uint8List.fromList(
        utf8.encode(jsonEncode({'contentType': oldType, 'metadata': oldMeta})),
      ),
    );

/// A prior state of the key an act runs over.
final class Prior {
  const Prior(this.name, this.old, {this.legacySidecar = false});

  final String name;

  /// What the key holds before the act; null for no object.
  final Stored? old;

  /// Whether the metadata sits in a 1.0.0 sidecar written to the disk
  /// directly.
  final bool legacySidecar;
}

final priors = [
  const Prior('no object', null),
  Prior('an object with no metadata', Stored(oldBody, null, const {})),
  Prior('an object with metadata', Stored(oldBody, oldType, oldMeta)),
  Prior(
    'an object with a 1.0.0 sidecar',
    Stored(oldBody, oldType, oldMeta),
    legacySidecar: true,
  ),
];

Stream<List<int>> threeChunks() async* {
  yield newBody.sublist(0, 3);
  yield newBody.sublist(3, 6);
  yield newBody.sublist(6);
}

/// One write path. [next] is the object the key holds afterwards; null
/// after a delete.
final class Act {
  const Act(
    this.name,
    this.run,
    this.next, {
    this.needsObject = false,
    this.source,
  });

  final String name;
  final Future<void> Function(FileSystemBackend b, String key) run;
  final Stored? Function(Stored? old) next;

  /// The act is defined only over a key that holds an object.
  final bool needsObject;

  /// What `copy` reads from `src`; null when the act reads no source.
  final Stored? source;
}

final acts = <Act>[
  Act(
    'write with metadata',
    (b, key) => b.write(
      key,
      newBody,
      const WriteOptions(contentType: newType, metadata: newMeta),
    ),
    (_) => Stored(newBody, newType, newMeta),
  ),
  Act(
    'write with none',
    (b, key) => b.write(key, newBody),
    (_) => Stored(newBody, null, const {}),
  ),
  Act(
    'writeStream with metadata',
    (b, key) => b.writeStream(
      key,
      threeChunks(),
      const WriteOptions(contentType: newType, metadata: newMeta),
    ),
    (_) => Stored(newBody, newType, newMeta),
  ),
  Act(
    'writeStream with none',
    (b, key) => b.writeStream(key, threeChunks()),
    (_) => Stored(newBody, null, const {}),
  ),
  Act(
    'copy from a source with metadata',
    (b, key) => b.copy('src', key),
    (_) => Stored(newBody, srcType, srcMeta),
    source: Stored(newBody, srcType, srcMeta),
  ),
  Act(
    'copy from a source with none',
    (b, key) => b.copy('src', key),
    (_) => Stored(newBody, null, const {}),
    source: Stored(newBody, null, const {}),
  ),
  Act(
    'replaceMetadata',
    (b, key) => b.replaceMetadata(key, contentType: newType, metadata: newMeta),
    (old) => Stored(old!.body, newType, newMeta),
    needsObject: true,
  ),
  Act(
    'replaceMetadata to none',
    (b, key) => b.replaceMetadata(key),
    (old) => Stored(old!.body, null, const {}),
    needsObject: true,
  ),
  Act('delete', (b, key) => b.delete(key), (_) => null, needsObject: true),
];

const _key = 'dir/k';

/// The lock files of a bucket: each stripe lock is one of them.
bool _isStripeLock(String path) => path.contains('/.cellar/locks/');

/// A disk that records every lock it is asked for, and, once [arm] is called,
/// replaces the body at [bodyPath] after each read of the sidecar, [replacements]
/// times: a writer that keeps committing between two stats of one body.
final class _ReplacingBodyDisk extends VolatileFileSystem {
  _ReplacingBodyDisk(this.bodyPath, this.replacements);

  final String bodyPath;
  final int replacements;
  int replaced = 0;
  bool _armed = false;
  bool _sidecarRead = false;
  final List<String> lockCalls = [];

  void arm() {
    _armed = true;
    lockCalls.clear();
  }

  @override
  Future<Uint8List> readFilePrefix(String path, {required int max}) {
    if (path.endsWith('.meta.json')) _sidecarRead = true;
    return super.readFilePrefix(path, max: max);
  }

  @override
  Future<FileFacts?> statFile(String path) async {
    if (_armed && path == bodyPath && _sidecarRead && replaced < replacements) {
      _sidecarRead = false;
      replaced++;
      // Longer than the body it replaces: a shorter overwrite keeps the old
      // length until a flush, so its size would not change.
      await overwriteFile(
        bodyPath,
        Uint8List.fromList(List.filled(40 + replaced, 0x78)),
      );
    }
    return super.statFile(path);
  }

  @override
  Future<StoreLock> lockFile(
    String path, {
    Duration wait = storeLockWait,
    bool shared = false,
  }) {
    if (_armed) lockCalls.add(path);
    return super.lockFile(path, wait: wait, shared: shared);
  }
}

/// A disk that, once [arm] is called, replaces the sidecar at [sidecarPath]
/// after each odd read of it, [replacements] times: a writer that keeps
/// committing between the two reads a sidecar gets. The replacement adds
/// spaces, which the sidecar's JSON ignores.
final class _ReplacingSidecarDisk extends VolatileFileSystem {
  _ReplacingSidecarDisk(this.sidecarPath, this.replacements);

  final String sidecarPath;
  final int replacements;
  int replaced = 0;
  bool _armed = false;
  int _reads = 0;
  final List<String> lockCalls = [];

  void arm() {
    _armed = true;
    lockCalls.clear();
  }

  @override
  Future<Uint8List> readFilePrefix(String path, {required int max}) async {
    final bytes = await super.readFilePrefix(path, max: max);
    if (_armed && path == sidecarPath && replaced < replacements) {
      _reads++;
      if (_reads.isOdd) {
        replaced++;
        await overwriteFile(
          sidecarPath,
          Uint8List.fromList([
            ...bytes,
            for (var i = 0; i < replaced; i++) 0x20,
          ]),
        );
      }
    }
    return bytes;
  }

  @override
  Future<StoreLock> lockFile(
    String path, {
    Duration wait = storeLockWait,
    bool shared = false,
  }) {
    if (_armed) lockCalls.add(path);
    return super.lockFile(path, wait: wait, shared: shared);
  }
}

/// A disk that, once [arm] is called, replaces the body at [bodyPath] as each
/// checksum read of it starts, [replacements] times: a writer that keeps
/// committing between a verify's stat and its read.
final class _ReplacingOpenDisk extends VolatileFileSystem {
  _ReplacingOpenDisk(this.bodyPath, this.replacements);

  final String bodyPath;
  final int replacements;
  int replaced = 0;
  bool _armed = false;
  final List<String> lockCalls = [];

  void arm() {
    _armed = true;
    lockCalls.clear();
  }

  @override
  Stream<List<int>> openRead(String path) async* {
    if (_armed && path == bodyPath && replaced < replacements) {
      replaced++;
      await overwriteFile(
        bodyPath,
        Uint8List.fromList(List.filled(40 + replaced, 0x79)),
      );
    }
    yield* super.openRead(path);
  }

  @override
  Future<StoreLock> lockFile(
    String path, {
    Duration wait = storeLockWait,
    bool shared = false,
  }) {
    if (_armed) lockCalls.add(path);
    return super.lockFile(path, wait: wait, shared: shared);
  }
}

void registerFileSystemSidecarTests() {
  for (final level in _levels) {
    _registerCrashCases(level);
  }
  _registerSingleCases();
}

/// The runs of each crash case: null is the durable disk.
const List<Durability?> _levels = [null, Durability.relaxed];

String _on(Durability? level) => level == null ? '' : ', on a barrier disk';

void _registerCrashCases(Durability? level) {
  bool stored(bool returned) => returned && level != Durability.relaxed;

  for (final act in acts) {
    group('${act.name}${_on(level)}', () {
      for (final prior in priors) {
        if (act.needsObject && prior.old == null) continue;
        final next = act.next(prior.old);
        // An update to no metadata over an object that has none changes
        // nothing, and so does nothing to crash.
        if (act.name == 'replaceMetadata to none' &&
            prior.old!.contentType == null &&
            !prior.legacySidecar) {
          continue;
        }

        test('over ${prior.name}', () async {
          await forEveryCrashState(
            level: level,
            arrange: (b) async {
              final source = act.source;
              if (source != null) {
                await b.write(
                  'src',
                  source.body,
                  WriteOptions(
                    contentType: source.contentType,
                    metadata: source.metadata,
                  ),
                );
              }
              final old = prior.old;
              if (old == null) {
                await b.write('other', oldBody);
              } else {
                await b.write(
                  _key,
                  old.body,
                  prior.legacySidecar
                      ? const WriteOptions()
                      : WriteOptions(
                          contentType: old.contentType,
                          metadata: old.metadata,
                        ),
                );
              }
            },
            arrangeOnDisk: prior.legacySidecar
                ? (disk) => writeLegacySidecar(disk, _key)
                : null,
            act: (b) => act.run(b, _key),
            check: (fresh, returned) async {
              await expectOldOrNew(
                fresh,
                _key,
                old: prior.old,
                next: next,
                returned: stored(returned),
              );
              final source = act.source;
              if (source != null) {
                expect(
                  _same(await held(fresh, 'src'), source),
                  isTrue,
                  reason: 'the copy source changed',
                );
              }
            },
          );
        });
      }
    }, timeout: level == null ? null : t(20));
  }

  // The disk's clock stands still, so every body, temp and replaced body
  // carries the same modification time. The commit moves the new body's time
  // off that tie by one microsecond, and the reader tells the two bodies apart
  // by their times, exactly: no tolerance of a grain may make them one. The
  // clock is run at a whole second, where a tolerance of a grain fires, and on
  // a clock off a whole millisecond, where exact matching still tells a
  // microsecond tie apart. That second case is green with or without the
  // tolerance: the tolerance fires only when the older time is itself a whole
  // millisecond or second, and this one is not.
  for (final (label, tick) in [
    ('a whole second', DateTime.fromMillisecondsSinceEpoch(1000, isUtc: true)),
    (
      'a clock off a whole millisecond',
      DateTime.fromMicrosecondsSinceEpoch(1234567, isUtc: true),
    ),
  ]) {
    group('a body of the same size and time as the one it replaces, $label'
        '${_on(level)}', () {
      final first = Stored(bytes('aaaa'), 'a/a', const {'who': 'first'});
      final second = Stored(bytes('bbbb'), 'b/b', const {'who': 'second'});
      final legacy = Stored(bytes('aaaa'), oldType, oldMeta);

      WriteOptions optionsOf(Stored s) =>
          WriteOptions(contentType: s.contentType, metadata: s.metadata);

      void sameTick(
        String name, {
        required Future<void> Function(FileSystemBackend b) arrange,
        Future<void> Function(VolatileFileSystem disk)? arrangeOnDisk,
        required Future<void> Function(FileSystemBackend b) act,
        required Stored old,
        required Stored next,
      }) {
        test(name, () async {
          await forEveryCrashState(
            level: level,
            now: () => tick,
            arrange: arrange,
            arrangeOnDisk: arrangeOnDisk,
            act: act,
            check: (fresh, returned) => expectOldOrNew(
              fresh,
              _key,
              old: old,
              next: next,
              returned: stored(returned),
            ),
          );
        });
      }

      sameTick(
        'a copy over an object a write made',
        arrange: (b) async {
          await b.write('src', second.body, optionsOf(second));
          await b.write(_key, first.body, optionsOf(first));
        },
        act: (b) => b.copy('src', _key),
        old: first,
        next: second,
      );

      sameTick(
        'a write over an object a copy made',
        arrange: (b) async {
          await b.write('src', first.body, optionsOf(first));
          await b.copy('src', _key);
        },
        act: (b) => b.write(_key, second.body, optionsOf(second)),
        old: first,
        next: second,
      );

      sameTick(
        'a copy over an object with a 1.0.0 sidecar',
        arrange: (b) async {
          await b.write('src', second.body, optionsOf(second));
          await b.write(_key, legacy.body);
        },
        arrangeOnDisk: (disk) => writeLegacySidecar(disk, _key),
        act: (b) => b.copy('src', _key),
        old: legacy,
        next: second,
      );

      sameTick(
        'a write over an object with a 1.0.0 sidecar',
        arrange: (b) => b.write(_key, legacy.body),
        arrangeOnDisk: (disk) => writeLegacySidecar(disk, _key),
        act: (b) => b.write(_key, second.body, optionsOf(second)),
        old: legacy,
        next: second,
      );

      sameTick(
        'a write of the same bytes under different metadata',
        arrange: (b) => b.write(_key, first.body, optionsOf(first)),
        act: (b) => b.write(
          _key,
          first.body,
          const WriteOptions(contentType: 'b/b', metadata: {'who': 'second'}),
        ),
        old: first,
        next: Stored(first.body, 'b/b', const {'who': 'second'}),
      );
    });
  }
}

void _registerSingleCases() {
  group('single cases', () {
    test('replaceMetadata of a missing key throws ObjectNotFoundError and '
        'writes nothing', () async {
      final disk = VolatileFileSystem();
      final backend = fileSystemBackendWithSeams('/store', os: disk);
      await backend.write('other', oldBody);
      await expectLater(
        backend.replaceMetadata(
          'missing',
          contentType: newType,
          metadata: newMeta,
        ),
        throwsA(isA<ObjectNotFoundError>()),
      );
      expect(await backend.head('missing'), isNull);
      final names = [
        await for (final entry in disk.listFolder('/store', recursive: true))
          if (!entry.path.startsWith('/store/.cellar')) entry.path,
      ];
      // `other` holds its body and its sidecar; the refused change to `missing`
      // writes nothing.
      expect(names, ['/store/other', '/store/other.meta.json']);
    });

    test('a body changed from outside still reads the metadata last '
        'written', () async {
      final disk = VolatileFileSystem();
      final backend = fileSystemBackendWithSeams('/store', os: disk);
      await backend.write(
        _key,
        oldBody,
        const WriteOptions(contentType: oldType, metadata: oldMeta),
      );
      await disk.writeFile('/store/$_key', bytes('written by something else'));
      final info = (await backend.head(_key))!;
      expect(info.size, 'written by something else'.length);
      expect(info.contentType, oldType);
      expect(info.metadata, oldMeta);

      await backend.write(
        _key,
        newBody,
        const WriteOptions(contentType: newType, metadata: newMeta),
      );
      await disk.writeFile('/store/$_key', bytes('and again, by hand'));
      final again = (await backend.head(_key))!;
      expect(again.size, 'and again, by hand'.length);
      expect(again.contentType, newType);
      expect(again.metadata, newMeta);
    });

    test('a head that a writer keeps changing reads the body under the key '
        'lock, with the information of the body it finds there', () async {
      final disk = _ReplacingBodyDisk('/store/$_key', 3);
      final backend = fileSystemBackendWithSeams('/store', os: disk);
      await backend.write(
        _key,
        oldBody,
        const WriteOptions(contentType: oldType, metadata: oldMeta),
      );
      disk.arm();
      final info = (await backend.head(_key))!;
      expect(disk.replaced, 3);
      expect(info.size, 40 + 3);
      expect(info.contentType, oldType);
      expect(info.metadata, oldMeta);
      expect(disk.lockCalls.where(_isStripeLock), isNotEmpty);
    });

    test('a head under a writer on a filesystem without file locks ends in a '
        'ReadError that says no writer is coordinated', () async {
      final disk = _ReplacingBodyDisk('/store/$_key', 1 << 30);
      final backend = fileSystemBackendWithSeams('/store', os: disk);
      await backend.write(
        _key,
        oldBody,
        const WriteOptions(contentType: oldType, metadata: oldMeta),
      );
      disk.lockSupported = false;
      disk.arm();
      await expectLater(
        backend.head(_key),
        throwsA(
          isA<ReadError>().having(
            (error) => error.cause.toString(),
            'cause',
            contains('the filesystem coordinates no writers'),
          ),
        ),
      );
      // Three optimistic rounds, then three more under the stripe, which
      // coordinates nothing here: the writer changes the body in each.
      expect(disk.replaced, 6);
    });

    test('a head whose sidecar a writer keeps replacing reads the entry under '
        'the key lock', () async {
      final disk = _ReplacingSidecarDisk('/store/$_key.meta.json', 3);
      final backend = fileSystemBackendWithSeams('/store', os: disk);
      await backend.write(_key, oldBody);
      await writeLegacySidecar(disk, _key);
      disk.arm();
      final info = (await backend.head(_key))!;
      expect(disk.replaced, 3);
      expect(info.contentType, oldType);
      expect(info.metadata, oldMeta);
      expect(disk.lockCalls.where(_isStripeLock), isNotEmpty);
    });

    test(
      'a listing of an entry whose sidecar a writer keeps replacing reads '
      'the entry under the key lock, and lists it with its information',
      () async {
        final disk = _ReplacingSidecarDisk('/store/$_key.meta.json', 3);
        final backend = fileSystemBackendWithSeams('/store', os: disk);
        await backend.write(_key, oldBody);
        await writeLegacySidecar(disk, _key);
        disk.arm();
        final page = await backend.listPage('', limit: 10, withInfo: true);
        final entry = page.entries.single;
        expect(disk.replaced, 3);
        expect(entry.info?.contentType, oldType);
        expect(entry.info?.metadata, oldMeta);
        expect(disk.lockCalls.where(_isStripeLock), isNotEmpty);
      },
    );

    test('a verify that a writer keeps replacing the body answers under the '
        'key lock', () async {
      final disk = _ReplacingOpenDisk('/store/$_key', 4);
      final backend = fileSystemBackendWithSeams(
        '/store',
        os: disk,
        checksum: true,
      );
      await backend.write(_key, oldBody);
      disk.arm();
      await expectLater(
        backend.capabilities.verifier!.verify(_key),
        throwsA(isA<CorruptedObjectError>()),
      );
      expect(disk.replaced, 4);
      expect(disk.lockCalls.where(_isStripeLock), isNotEmpty);
    });

    for (final level in _levels) {
      test('two replaces of one size at one clock value, with different '
          'metadata, each read their own${_on(level)}', () async {
        final tick = DateTime.fromMillisecondsSinceEpoch(1000, isUtc: true);
        final first = Stored(bytes('aaaa'), 'a/a', const {'who': 'first'});
        final second = Stored(bytes('bbbb'), 'b/b', const {'who': 'second'});
        await forEveryCrashState(
          level: level,
          now: () => tick,
          arrange: (b) => b.write(
            _key,
            first.body,
            WriteOptions(
              contentType: first.contentType,
              metadata: first.metadata,
            ),
          ),
          act: (b) => b.write(
            _key,
            second.body,
            WriteOptions(
              contentType: second.contentType,
              metadata: second.metadata,
            ),
          ),
          check: (fresh, returned) => expectOldOrNew(
            fresh,
            _key,
            old: first,
            next: second,
            returned: returned && level != Durability.relaxed,
          ),
        );
      });
    }
  });

  group(
    'a crash before the rename keeps an unknown field of the old entry',
    () {
      test(
        'in every state the crash leaves, the old entry keeps the field',
        () async {
          final oldBytes = Uint8List.fromList([1, 2, 3]);
          final newBytes = Uint8List.fromList([4, 5, 6, 7]);
          for (var kill = 1; kill <= 12; kill++) {
            final disk = VolatileFileSystem(now: () => DateTime.utc(2026));
            final backend = fileSystemBackendWithSeams('/store', os: disk);
            await backend.write(
              'k',
              oldBytes,
              const WriteOptions(contentType: 'old/t', metadata: {'m': '1'}),
            );
            final json = (jsonDecode(
              utf8.decode(await disk.readFile('/store/k.meta.json')),
            ) as Map).cast<String, Object?>()..['futureField'] = 'kept';
            await disk.writeFile(
              '/store/k.meta.json',
              Uint8List.fromList(utf8.encode(jsonEncode(json))),
            );
            disk.settle();

            disk.failAt(kill);
            try {
              await backend.write(
                'k',
                newBytes,
                const WriteOptions(contentType: 'new/t', metadata: {'m': '2'}),
              );
            } on Object {
              // The crash, or a write that finished before the kill point.
            }
            for (final state in disk.crashStates()) {
              if (!await state.fileExists('/store/k.meta.json')) continue;
              final sidecar = utf8.decode(
                await state.readFile('/store/k.meta.json'),
              );
              expect(
                sidecar,
                contains('"futureField":"kept"'),
                reason: 'the field was lost at kill $kill',
              );
            }
          }
        },
      );
    },
  );

  group('F3: a sidecar field this build does not know', () {
    final when = DateTime.utc(2026, 1, 1, 12);
    late VolatileFileSystem disk;
    late FileSystemBackend backend;

    setUp(() {
      disk = VolatileFileSystem(now: () => when);
      backend = fileSystemBackendWithSeams('/store', os: disk);
    });

    Future<Map<String, Object?>> sidecarJson(String key) async {
      final bytes = await disk.readFile('/store/$key.meta.json');
      return (jsonDecode(utf8.decode(bytes)) as Map).cast<String, Object?>();
    }

    Future<void> plantFuture(String key) async {
      final json = await sidecarJson(key);
      json['futureField'] = 'kept';
      await disk.writeFile(
        '/store/$key.meta.json',
        Uint8List.fromList(utf8.encode(jsonEncode(json))),
      );
    }

    test('stays at the top level through replaceMetadata and stamp', () async {
      await backend.write(
        'k',
        oldBody,
        const WriteOptions(contentType: oldType, metadata: oldMeta),
      );
      await plantFuture('k');

      await backend.replaceMetadata(
        'k',
        contentType: newType,
        metadata: newMeta,
      );
      expect((await sidecarJson('k'))['futureField'], 'kept');

      await backend.capabilities.ageStamps!.stamp(
        'k',
        agedFrom: DateTime.utc(2025, 6, 1),
        ifMatch: (await backend.head('k'))!.etag!,
      );
      expect((await sidecarJson('k'))['futureField'], 'kept');
    });

    test('a write over the key drops the field: a new object is born with '
        'none', () async {
      await backend.write(
        'k',
        oldBody,
        const WriteOptions(contentType: oldType, metadata: oldMeta),
      );
      await plantFuture('k');

      await backend.write(
        'k',
        newBody,
        const WriteOptions(contentType: newType, metadata: newMeta),
      );
      expect((await sidecarJson('k')).containsKey('futureField'), isFalse);
      expect((await backend.head('k'))!.metadata, newMeta);
    });

    test('a copy starts with none, and the source keeps its own', () async {
      await backend.write(
        'src',
        oldBody,
        const WriteOptions(contentType: oldType, metadata: oldMeta),
      );
      await plantFuture('src');

      await backend.copy('src', 'copied');
      expect((await sidecarJson('copied')).containsKey('futureField'), isFalse);
      expect((await sidecarJson('src'))['futureField'], 'kept');
    });

    test('a move carries the source\'s field and none of the destination\'s, '
        'onto a key that already holds an object', () async {
      await backend.write(
        'src',
        oldBody,
        const WriteOptions(contentType: oldType, metadata: oldMeta),
      );
      await plantFuture('src');
      await backend.write(
        'dst',
        newBody,
        const WriteOptions(contentType: newType, metadata: newMeta),
      );
      final dst = await sidecarJson('dst');
      dst['other'] = 2;
      await disk.writeFile(
        '/store/dst.meta.json',
        Uint8List.fromList(utf8.encode(jsonEncode(dst))),
      );

      await backend.capabilities.mover!.move('src', 'dst');

      final moved = await sidecarJson('dst');
      expect(moved['futureField'], 'kept');
      expect(moved.containsKey('other'), isFalse);
      expect(await disk.fileExists('/store/src.meta.json'), isFalse);
    });

    test(
      'an orphaned sidecar with the field is still cellar\'s and is swept',
      () async {
        await backend.write(
          'gone',
          oldBody,
          const WriteOptions(contentType: oldType, metadata: oldMeta),
        );
        await plantFuture('gone');
        await disk.deleteFile('/store/gone');

        await backend.capabilities.leftovers!.sweep();

        expect(await disk.fileExists('/store/gone.meta.json'), isFalse);
      },
    );

    test('a copy onto a key that holds an object with another field has '
        'neither', () async {
      await backend.write(
        'src',
        oldBody,
        const WriteOptions(contentType: oldType, metadata: oldMeta),
      );
      await plantFuture('src');
      await backend.write(
        'dst',
        newBody,
        const WriteOptions(contentType: newType, metadata: newMeta),
      );
      final dst = await sidecarJson('dst');
      dst['other'] = 2;
      await disk.writeFile(
        '/store/dst.meta.json',
        Uint8List.fromList(utf8.encode(jsonEncode(dst))),
      );

      await backend.copy('src', 'dst');

      final copied = await sidecarJson('dst');
      expect(copied.containsKey('futureField'), isFalse);
      expect(copied.containsKey('other'), isFalse);
    });
  });
}
