/// The shared part of the later-minor battery: a store that a later 2.x build
/// wrote into loses nothing under this build. It holds the seed run, the carry
/// table (F3) and the injection as data. Each owner's part (a medium, its raw
/// writes and its reserved-space checks) implements [LaterMinorOwner] in its
/// own folder. The expectations come from the format rules and the rulings,
/// never from what this code does.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:cellar/src/rules/key_validation.dart' show encryptedStateKey;
import 'package:test/test.dart';

import '../../tool/compat/api_2/adapter.dart';
import '../../tool/compat/core/compat_store.dart';
import '../../tool/compat/core/dump.dart';
import '../../tool/compat/core/model.dart';
import '../../tool/compat/core/ops.dart';
import '../../tool/compat/core/run.dart';
import '../harness/fake_encryptor.dart';

/// Where a field a later minor added goes, by operation (F3): an in-place
/// change keeps it, a write over the key and a copy start with none, a move
/// carries the source's own, and a delete takes the object with it.
enum Carry { keeps, startsNone, fromSource, gone }

/// The carry table of every owner, as the rules state it. Its keys are the op
/// names that [laterMinorCarryOver] reads.
const Map<String, Carry> laterMinorCarry = {
  'write': Carry.startsNone,
  'writeStream': Carry.startsNone,
  'replaceMetadata': Carry.keeps,
  'copy': Carry.startsNone,
  'move': Carry.fromSource,
  'delete': Carry.gone,
};

/// The two stacks an owner runs on.
enum Stack { plain, encrypted }

/// The seeds a gate run holds. An owner may register fewer, as its seed list.
const List<int> laterMinorSeeds = [1, 2, 3, 4];

/// The op count of a seed run: 0 to 149 before the injection, 150 to 299 after.
const int laterMinorOpCount = 300;
const int laterMinorInjectAt = 150;

/// The name and value of the field a later minor adds to every object record,
/// and of the field it adds to the format mark.
const String laterMinorField = 'futureField';
const String laterMinorFieldValue = 'kept';
const int laterMinorMinor = 1;
const String laterMinorMarkField = 'future';
const String laterMinorMarkValue = 'keep';

/// The bytes a later minor's stranger holds in the reserved space. A clear
/// removes it (S4); every other operation leaves it byte for byte.
final Uint8List laterMinorStrangerBytes = Uint8List.fromList([9, 8, 7]);

/// The carry of [op] applied to [carried], the keys whose record holds the
/// injected field.
void laterMinorCarryOver(Set<String> carried, Op op) {
  switch (op) {
    case WriteOp(:final key):
      if (laterMinorCarry['write'] == Carry.startsNone) carried.remove(key);
    case WriteStreamOp(:final key):
      if (laterMinorCarry['writeStream'] == Carry.startsNone) {
        carried.remove(key);
      }
    case CopyOp(:final to):
      if (laterMinorCarry['copy'] == Carry.startsNone) carried.remove(to);
    case MoveOp(:final from, :final to):
      final held = carried.remove(from);
      if (held && laterMinorCarry['move'] == Carry.fromSource) {
        carried.add(to);
      } else {
        carried.remove(to);
      }
    case DeleteOp(:final key):
      if (laterMinorCarry['delete'] == Carry.gone) carried.remove(key);
    default:
      // A metadata change keeps the field; a read or a listing changes nothing.
      break;
  }
}

/// One owner's medium: the raw form of its store, the injection written into
/// it by hand, and the checks of its reserved space. Each seed makes a fresh
/// medium; [engine] builds a new backend over the same medium on each call,
/// as a reopen does.
abstract interface class LaterMinorOwner {
  /// The owner's name in test names and messages.
  String get label;

  /// A backend over this owner's medium. [durability] is null for an owner
  /// that has no such level.
  StorageBackend engine(Durability? durability);

  /// The object keys on the medium now, outside the reserved space.
  Future<List<String>> objectKeys();

  /// Adds the later minor's fields to the medium, raw: a field in every object
  /// record, a field in the format mark, and a stranger in the reserved space.
  Future<void> inject();

  /// Whether the raw record of [key] holds [laterMinorField].
  Future<bool> holdsField(String key);

  /// After the run and before a clear: the mark keeps its minor and field, and
  /// the stranger is byte for byte.
  Future<void> expectReservedKept(String label);

  /// After a clear: the stranger is gone (S4) and the mark keeps its minor and
  /// field (F7).
  Future<void> expectAfterClear(String label);

  /// Checks that only the owner has beyond the object records, such as a body
  /// left without its record. Runs after the final dump.
  Future<void> expectWhole(String label);
}

/// The stack over [inner]: the engine itself, or the encrypted layer over it.
StorageBackend laterMinorStack(StorageBackend inner, Stack stack) =>
    switch (stack) {
      Stack.plain => inner,
      Stack.encrypted => EncryptedBackend(
        inner: inner,
        encryptor: FakeEncryptor(),
        keyResolver: const FixedKeyResolver('later-minor-key'),
      ),
    };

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
    if (!expected.text.startsWith('error ')) laterMinorCarryOver(carried, op);
    final actual = await runOne(store, op);
    if (!expected.matches(actual)) {
      fail(
        '$label: op $index (${op.describe()}) answered ${actual.text}, '
        'the model ${expected.text}',
      );
    }
  }
}

/// Opens a cellar over [backend] and its compat store.
Future<({Cellar cellar, CompatStore store, StorageBackend backend})> _openOver(
  StorageBackend backend,
) async {
  final cellar = Cellar.withBackends({
    'default': backend,
  }, defaultBucket: 'default');
  await cellar.open();
  return (cellar: cellar, store: CellarCompatStore(cellar), backend: backend);
}

Map<String, Object?> _jsonOf(Uint8List bytes) =>
    (jsonDecode(utf8.decode(bytes)) as Map).cast<String, Object?>();

/// Writes the later minor's field into the encryption state record through the
/// inner store's own write, so the record's identity is the store's own.
Future<void> _writeStateField(StorageBackend inner) async {
  final json = _jsonOf(await inner.read(encryptedStateKey));
  json[laterMinorField] = laterMinorFieldValue;
  await inner.write(
    encryptedStateKey,
    Uint8List.fromList(utf8.encode(jsonEncode(json))),
    const WriteOptions(encrypt: false),
  );
  await inner.dispose();
}

/// Reads the encryption state record through the inner store: the field stays.
Future<void> _expectStateField(StorageBackend inner, String label) async {
  final json = _jsonOf(await inner.read(encryptedStateKey));
  await inner.dispose();
  expect(
    json[laterMinorField],
    laterMinorFieldValue,
    reason: '$label: the encryption state lost the field',
  );
}

/// Stamps [key] and patches its metadata, through the store's own calls.
Future<void> _stampAndPatch(
  ({Cellar cellar, CompatStore store, StorageBackend backend}) open,
  String key, {
  required String label,
}) async {
  final info = await open.backend.head(key);
  expect(info, isNotNull, reason: '$label: $key is missing before a stamp');
  final etag = info!.etag;
  expect(etag, isNotNull, reason: '$label: $key has no etag to stamp');
  final stamper = open.backend.capabilities.ageStamps;
  expect(stamper, isNotNull, reason: '$label: the backend offers no age stamp');
  await stamper!.stamp(key, agedFrom: DateTime.utc(2026, 1, 2), ifMatch: etag!);
  await open.cellar.patchMetadata(key, set: const {'patched': 'yes'});
}

/// Runs one seed of [owner] on [stack] and [durability] end to end: the ops
/// before the injection, the injection, the ops after it with a sweep, a
/// reopen, the model's dump, and the reserved-space and carry expectations.
Future<void> runLaterMinorSeed(
  LaterMinorOwner owner, {
  required Stack stack,
  required int seed,
  Durability? durability,
  bool clearApplies = true,
}) async {
  final level = durability == null ? '' : ' ${durability.name}';
  final label = '${owner.label} ${stack.name}$level seed $seed';
  final ops = generateOps(
    seed,
    laterMinorOpCount,
    mix: const OpMix(maxBody: 4096),
  );
  final model = ModelStore();
  final carried = <String>{};

  var open = await _openOver(laterMinorStack(owner.engine(durability), stack));
  await _runSpan(
    open.store,
    model,
    ops,
    0,
    laterMinorInjectAt,
    carried,
    label: label,
  );
  await open.store.dispose();
  await open.cellar.dispose();

  await owner.inject();
  if (stack == Stack.encrypted) {
    await _writeStateField(owner.engine(durability));
  }
  carried.addAll(await owner.objectKeys());
  // The state record is an object of the inner store, and its write over the
  // key starts its object fields with none (F3); its own field is checked in
  // the state record instead.
  carried.remove(encryptedStateKey);

  open = await _openOver(laterMinorStack(owner.engine(durability), stack));
  await _runSpan(open.store, model, ops, 150, 200, carried, label: label);
  await open.backend.capabilities.leftovers!.sweep();
  await _runSpan(open.store, model, ops, 200, 250, carried, label: label);
  await open.store.dispose();
  await open.cellar.dispose();

  open = await _openOver(laterMinorStack(owner.engine(durability), stack));
  await _runSpan(
    open.store,
    model,
    ops,
    250,
    laterMinorOpCount,
    carried,
    label: label,
  );

  expect(
    await StoreDump.of(open.store),
    StoreDump.ofModel(model),
    reason: '$label: the final dump differs from the model',
  );
  await owner.expectWhole(label);

  for (final key in await owner.objectKeys()) {
    final holds = await owner.holdsField(key);
    expect(
      holds,
      carried.contains(key),
      reason:
          '$label: the field of $key is ${holds ? 'there' : 'gone'} '
          'but the rules say it ${carried.contains(key) ? 'stays' : 'is gone'}\n'
          'ops that name it:\n'
          '${[for (final op in ops)
            if (op.describe().contains(key)) op.describe()].join('\n')}',
    );
  }
  await owner.expectReservedKept(label);

  final touched = [
    for (final key in await owner.objectKeys())
      if (carried.contains(key)) key,
  ].take(3);
  for (final key in touched) {
    await _stampAndPatch(open, key, label: label);
    expect(
      await owner.holdsField(key),
      isTrue,
      reason: '$label: a stamp or a patch dropped the field of $key',
    );
  }
  if (stack == Stack.encrypted) {
    await _expectStateField(owner.engine(durability), label);
  }

  if (clearApplies) {
    await open.backend.capabilities.clearer!.clear();
    await owner.expectAfterClear(label);
  }

  await open.store.dispose();
  await open.cellar.dispose();
}

/// Registers the seed tests of [owner]: every stack, every durability the
/// owner has, every seed in [laterMinorSeeds].
///
/// [clearApplies] is false for an owner whose record a clear removes by design
/// (its record is bucket content): the seeds then skip the clear and its check.
void registerLaterMinorOwner(
  String name,
  LaterMinorOwner Function() owner, {
  required List<Durability?> durabilities,
  required List<int> seeds,
  required Timeout timeout,
  bool clearApplies = true,
  List<Stack> stacks = Stack.values,
}) {
  group('a later minor on $name', () {
    for (final stack in stacks) {
      for (final durability in durabilities) {
        for (final seed in seeds) {
          final level = durability == null ? '' : ' ${durability.name}';
          test('${stack.name}$level seed $seed', () async {
            await runLaterMinorSeed(
              owner(),
              stack: stack,
              seed: seed,
              durability: durability,
              clearApplies: clearApplies,
            );
          }, timeout: timeout);
        }
      }
    }
  });
}
