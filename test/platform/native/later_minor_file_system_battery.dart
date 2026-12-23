/// A store that a later 2.x wrote into loses nothing under this build. The
/// injector writes what a later minor adds into a store that the compat driver
/// wrote, by hand, through the raw disk; the run continues the seed on this
/// build, and the expectations come from the format rules (F3, F7, S4) and the
/// rulings, never from what this code does. Run by the native suite.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:cellar/src/backends/file_system/file_system_backend_native.dart';
import 'package:test/test.dart';

import '../../../tool/compat/api_2/adapter.dart';
import '../../../tool/compat/core/compat_store.dart';
import '../../../tool/compat/core/dump.dart';
import '../../../tool/compat/core/model.dart';
import '../../../tool/compat/core/ops.dart';
import '../../../tool/compat/core/run.dart';
import '../../harness/fake_encryptor.dart';
import '../../harness/timeouts.dart';
import '../../harness/volatile_file_system.dart';

/// Where a field a later minor added goes, by operation, per rule F3: an
/// in-place change keeps it, a write over the key and a copy start with none,
/// a move carries the source's own, and a delete takes the object with it.
enum Carry { keeps, startsNone, fromSource, gone }

/// The file system's carry table, as the rules state it. Each operation is a
/// row; the test applies it to the set of keys whose record holds the field.
const Map<String, Carry> fileSystemCarry = {
  'write': Carry.startsNone,
  'writeStream': Carry.startsNone,
  'replaceMetadata': Carry.keeps,
  'copy': Carry.startsNone,
  'move': Carry.fromSource,
  'delete': Carry.gone,
};

/// The two stacks an owner runs on.
enum Stack { plain, encrypted }

/// The durability levels an owner runs at.
const List<Durability> _durabilities = [Durability.relaxed, Durability.strict];

/// The seeds a gate run holds.
const List<int> _seeds = [1, 2, 3, 4];

/// The op count of a seed run: 0 to 149 before the injection, 150 to 299 after.
const int _opCount = 300;
const int _injectAt = 150;

const String _root = '/store';
const String _fieldName = 'futureField';
const String _fieldValue = 'kept';
const String _markPath = '$_root/.cellar/format';
const String _strangerFile = '$_root/.cellar/later.bin';
const String _strangerFolderFile = '$_root/.cellar/later/x.bin';
final Uint8List _strangerBytes = Uint8List.fromList([9, 8, 7]);
final Uint8List _strangerFolderBytes = Uint8List.fromList([1, 1]);

/// The keys of every sidecar on [disk] outside the reserved folder.
Future<List<String>> _sidecarKeys(VolatileFileSystem disk) async {
  final keys = <String>[];
  await for (final entry in disk.listFolder(_root, recursive: true)) {
    if (!entry.isFile) continue;
    final path = entry.path;
    if (!path.endsWith('.meta.json') || path.startsWith('$_root/.cellar/')) {
      continue;
    }
    keys.add(
      path.substring(_root.length + 1, path.length - '.meta.json'.length),
    );
  }
  keys.sort();
  return keys;
}

/// The keys of the objects on [disk]: a sidecar with its body beside it.
Future<List<String>> _keysOnDisk(VolatileFileSystem disk) async => [
  for (final key in await _sidecarKeys(disk))
    if (await disk.fileExists('$_root/$key')) key,
];

Future<Map<String, Object?>> _readJson(
  VolatileFileSystem disk,
  String path,
) async => (jsonDecode(utf8.decode(await disk.readFile(path))) as Map)
    .cast<String, Object?>();

Future<void> _writeJson(
  VolatileFileSystem disk,
  String path,
  Map<String, Object?> json,
) => disk.writeFile(path, Uint8List.fromList(utf8.encode(jsonEncode(json))));

/// The injection: a field a later minor adds to every record, a later minor's
/// fields on the format mark, and a stranger file and a stranger folder in the
/// reserved folder. Written by hand through the raw disk.
Future<void> _inject(VolatileFileSystem disk) async {
  for (final key in await _keysOnDisk(disk)) {
    final path = '$_root/$key.meta.json';
    final json = await _readJson(disk, path);
    json[_fieldName] = _fieldValue;
    await _writeJson(disk, path, json);
  }
  final mark = await _readJson(disk, _markPath);
  mark['minor'] = 1;
  mark['future'] = 'keep';
  await _writeJson(disk, _markPath, mark);
  await disk.writeFile(_strangerFile, _strangerBytes);
  await disk.createFolder('$_root/.cellar/later');
  await disk.writeFile(_strangerFolderFile, _strangerFolderBytes);
}

/// Applies the carry rules of [fileSystemCarry] for one op to [carried], the
/// keys whose record holds the injected field.
void _carry(Set<String> carried, Op op) {
  switch (op) {
    case WriteOp(:final key):
      if (fileSystemCarry['write'] == Carry.startsNone) carried.remove(key);
    case WriteStreamOp(:final key):
      if (fileSystemCarry['writeStream'] == Carry.startsNone) {
        carried.remove(key);
      }
    case CopyOp(:final to):
      if (fileSystemCarry['copy'] == Carry.startsNone) carried.remove(to);
    case MoveOp(:final from, :final to):
      final held = carried.remove(from);
      if (held && fileSystemCarry['move'] == Carry.fromSource) {
        carried.add(to);
      } else {
        carried.remove(to);
      }
    case DeleteOp(:final key):
      if (fileSystemCarry['delete'] == Carry.gone) carried.remove(key);
    default:
      // A metadata change keeps the field; a read or a listing changes nothing.
      break;
  }
}

/// Builds the store of a run: a file-system backend on [disk], wrapped in the
/// encrypted layer for the encrypted stack.
StorageBackend _backend(
  VolatileFileSystem disk,
  Stack stack,
  Durability durability,
) {
  final files = fileSystemBackendWithSeams(
    _root,
    os: disk,
    durability: durability,
  );
  return switch (stack) {
    Stack.plain => files,
    Stack.encrypted => EncryptedBackend(
      inner: files,
      encryptor: FakeEncryptor(),
      keyResolver: const FixedKeyResolver('later-minor-key'),
    ),
  };
}

Future<({Cellar cellar, CompatStore store, StorageBackend backend})> _open(
  VolatileFileSystem disk,
  Stack stack,
  Durability durability,
) async {
  final backend = _backend(disk, stack, durability);
  final cellar = Cellar.withBackends({
    'default': backend,
  }, defaultBucket: 'default');
  await cellar.open();
  return (cellar: cellar, store: CellarCompatStore(cellar), backend: backend);
}

/// Runs [ops] from [from] to [to] against [store] and [model], in step. Fails
/// at the first answer that differs from the model.
Future<void> _runSpan(
  CompatStore store,
  ModelStore model,
  List<Op> ops,
  int from,
  int to,
  Set<String> carried, {
  required String label,
}) async {
  for (var index = from; index < to; index++) {
    final op = ops[index];
    final expected = model.apply(op);
    // An op the rules refuse changes no object, so it moves no field.
    if (!expected.text.startsWith('error ')) _carry(carried, op);
    final actual = await runOne(store, op);
    if (!expected.matches(actual)) {
      fail(
        '$label: op $index (${op.describe()}) answered ${actual.text}, '
        'the model ${expected.text}',
      );
    }
  }
}

/// Runs one seed of one owner, stack and durability end to end.
Future<void> _runFileSystemSeed({
  required Stack stack,
  required Durability durability,
  required int seed,
}) async {
  final label = 'file_system ${stack.name} ${durability.name} seed $seed';
  final ops = generateOps(seed, _opCount, mix: const OpMix(maxBody: 4096));
  final disk = VolatileFileSystem(now: () => DateTime.utc(2026));
  final model = ModelStore();
  final carried = <String>{};

  var open = await _open(disk, stack, durability);
  await _runSpan(open.store, model, ops, 0, _injectAt, carried, label: label);
  await open.store.dispose();
  await open.cellar.dispose();

  await _inject(disk);
  carried.addAll(await _keysOnDisk(disk));

  open = await _open(disk, stack, durability);
  await _runSpan(open.store, model, ops, _injectAt, 200, carried, label: label);
  await open.backend.capabilities.leftovers!.sweep();
  await _runSpan(open.store, model, ops, 200, 250, carried, label: label);
  await open.store.dispose();
  await open.cellar.dispose();

  open = await _open(disk, stack, durability);
  await _runSpan(open.store, model, ops, 250, _opCount, carried, label: label);

  expect(
    await StoreDump.of(open.store),
    StoreDump.ofModel(model),
    reason: '$label: the final dump differs from the model',
  );

  // The rules: a move deletes the source's sidecar last, and a sidecar without
  // a body is no object. A sidecar left behind by a move is a difference.
  final orphans = [
    for (final key in await _sidecarKeys(disk))
      if (!await disk.fileExists('$_root/$key')) key,
  ];
  expect(
    orphans,
    isEmpty,
    reason:
        '$label: sidecars without a body, which a move should have deleted: '
        '$orphans\n'
        '${[for (final op in ops)
          if (orphans.any((key) => op.describe().contains(key))) op.describe()].join('\n')}',
  );

  for (final key in await _keysOnDisk(disk)) {
    final json = await _readJson(disk, '$_root/$key.meta.json');
    expect(
      json.containsKey(_fieldName),
      carried.contains(key),
      reason:
          '$label: the field of $key is ${carried.contains(key) ? 'gone' : 'there'} '
          'but the rules say it ${carried.contains(key) ? 'stays' : 'is gone'}\n'
          'ops that name it:\n'
          '${[for (final op in ops)
            if (op.describe().contains(key)) op.describe()].join('\n')}',
    );
  }

  final mark = await _readJson(disk, _markPath);
  expect(mark['minor'], 1, reason: '$label: the mark lost its higher minor');
  expect(mark['future'], 'keep', reason: '$label: the mark lost its field');
  expect(
    await disk.readFile(_strangerFile),
    _strangerBytes,
    reason: '$label: a stranger file changed',
  );
  expect(
    await disk.readFile(_strangerFolderFile),
    _strangerFolderBytes,
    reason: '$label: a stranger in a folder changed',
  );

  await open.backend.capabilities.clearer!.clear();
  expect(
    await disk.fileExists(_strangerFile),
    isFalse,
    reason: '$label: a clear kept a stranger file, S4 says it goes',
  );
  final afterClear = await _readJson(disk, _markPath);
  expect(afterClear['minor'], 1, reason: '$label: the clear lowered the minor');

  await open.store.dispose();
  await open.cellar.dispose();
}

/// The later-minor battery over the file-system owner.
void registerLaterMinorFileSystemTests() {
  group('a later minor on file_system', () {
    for (final stack in Stack.values) {
      for (final durability in _durabilities) {
        for (final seed in _seeds) {
          test('${stack.name} ${durability.name} seed $seed', () async {
            await _runFileSystemSeed(
              stack: stack,
              durability: durability,
              seed: seed,
            );
          }, timeout: t(60));
        }
      }
    }
  });
}
