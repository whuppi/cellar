// vm-only: builds FileSystemBackends over a real folder.
import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/backend.dart'
    show ObjectNotFoundError, ObjectInfo, PreconditionFailedError, WriteOptions;
import 'package:cellar/src/backends/file_system/file_system_backend_io.dart';

/// The keys every writer of the soak works on.
final List<String> soakKeys = [for (var i = 0; i < 8; i++) 'soak/k$i'];

/// One writer of the soak, with a backend of its own on [root]: [rounds]
/// rounds over [soakKeys] of a write with bytes, content type and metadata
/// that name the write, now and then a delete, a metadata change or a move.
///
/// A write's bytes begin with its number (four bytes, least significant
/// first) and then repeat its low byte; its content type is `type/<number>`
/// and its metadata holds `sig` and `len`. A metadata change sets a content
/// type `type/upd` and the metadata `upd`, which fit any body.
Future<void> runSoakWriter({
  required String root,
  required int writer,
  required int rounds,
  required int seed,
}) async {
  final backend = FileSystemBackend(root);
  final random = Random(seed);
  try {
    for (var round = 0; round < rounds; round++) {
      final key = soakKeys[random.nextInt(soakKeys.length)];
      final roll = random.nextInt(100);
      try {
        if (roll < 60) {
          final sig = (writer << 20) | round;
          final length = 8 + random.nextInt(300);
          final bytes = Uint8List(length)..fillRange(4, length, sig & 0xff);
          for (var i = 0; i < 4; i++) {
            bytes[i] = (sig >> (8 * i)) & 0xff;
          }
          await backend.write(
            key,
            bytes,
            WriteOptions(
              contentType: 'type/$sig',
              metadata: {'sig': '$sig', 'len': '$length'},
            ),
          );
        } else if (roll < 72) {
          await backend.delete(key);
        } else if (roll < 86) {
          await backend.replaceMetadata(
            key,
            contentType: 'type/upd',
            metadata: {'upd': '$writer-$round'},
          );
        } else {
          var other = soakKeys[random.nextInt(soakKeys.length)];
          if (other == key) other = soakKeys[(soakKeys.indexOf(key) + 1) % 8];
          await backend.capabilities.mover!.move(key, other);
        }
      } on ObjectNotFoundError {
        // The key was deleted or moved by another writer first.
      }
    }
  } finally {
    await backend.dispose();
  }
}

/// What is wrong with an object that [head] and [bytes] describe, or null
/// when they are one writer's write, or a metadata change over a whole body.
String? soakProblem(ObjectInfo head, Uint8List bytes) {
  if (head.size != bytes.length) {
    return '${head.key}: head says ${head.size} bytes, the read has '
        '${bytes.length}';
  }
  if (bytes.length < 8) return '${head.key}: ${bytes.length} bytes';
  var sig = 0;
  for (var i = 0; i < 4; i++) {
    sig |= bytes[i] << (8 * i);
  }
  for (var i = 4; i < bytes.length; i++) {
    if (bytes[i] != (sig & 0xff)) {
      return '${head.key}: the bytes of write $sig are mixed with others';
    }
  }
  if (head.metadata.containsKey('upd')) {
    return head.contentType == 'type/upd' && head.metadata.length == 1
        ? null
        : '${head.key}: a metadata change that is not whole: '
              '${head.contentType} ${head.metadata}';
  }
  if (head.contentType == 'type/$sig' &&
      head.metadata.length == 2 &&
      head.metadata['sig'] == '$sig' &&
      head.metadata['len'] == '${bytes.length}') {
    return null;
  }
  return '${head.key}: the body of write $sig carries the metadata '
      '${head.contentType} ${head.metadata}, ${bytes.length} bytes';
}

/// One look at every soak key through [backend]: the problems it found, and
/// how many keys it could check. A key that changed between the reads, which
/// its etag shows (its size and time where the store has none), is skipped.
Future<({List<String> problems, int checked})> sampleSoak(
  FileSystemBackend backend,
) async {
  final problems = <String>[];
  var checked = 0;
  for (final key in soakKeys) {
    final first = await backend.head(key);
    if (first == null) continue;
    final Uint8List bytes;
    try {
      bytes = await backend.read(key);
    } on ObjectNotFoundError {
      continue;
    }
    final second = await backend.head(key);
    if (second == null) continue;
    final unchanged = first.etag != null || second.etag != null
        ? first.etag == second.etag
        : first.size == second.size &&
              first.lastModified == second.lastModified;
    if (!unchanged) continue;
    checked++;
    final problem = soakProblem(first, bytes);
    if (problem != null) problems.add(problem);
  }
  return (problems: problems, checked: checked);
}

/// The key every counter writer adds to.
const String counterKey = 'counter/n';

/// One writer of the counter: adds one to the number stored at [counterKey]
/// [rounds] times, by a read, an addition and a write that is conditional on
/// the etag the read started from, starting the object with an `ifAbsent`
/// write. A change that fails its condition is read and tried again, up to
/// [maxAttempts] attempts in all. With [conditional] false the write carries no
/// condition, which loses increments: the fault the test shows the condition
/// fixes. Answers how many conditions failed.
Future<int> runCounterWriter({
  required String root,
  required int rounds,
  required int maxAttempts,
  bool conditional = true,
}) async {
  final backend = FileSystemBackend(root);
  var failed = 0;
  var attempts = 0;
  try {
    for (var round = 0; round < rounds; round++) {
      var added = false;
      while (!added) {
        if (++attempts > maxAttempts) {
          throw StateError(
            'the counter needed more than $maxAttempts attempts',
          );
        }
        // The etag is read before the bytes: bytes that are newer than their
        // etag only make the write fail.
        final head = await backend.head(counterKey);
        try {
          if (head == null) {
            await backend.write(
              counterKey,
              _counterBytes(1),
              WriteOptions(ifAbsent: conditional),
            );
          } else {
            final value = int.parse(
              String.fromCharCodes(await backend.read(counterKey)),
            );
            await backend.write(
              counterKey,
              _counterBytes(value + 1),
              WriteOptions(ifMatch: conditional ? head.etag : null),
            );
          }
          added = true;
        } on PreconditionFailedError {
          failed++;
        } on ObjectNotFoundError {
          // Cannot happen: nothing deletes the counter. Read again.
        }
      }
    }
  } finally {
    await backend.dispose();
  }
  return failed;
}

Uint8List _counterBytes(int value) => Uint8List.fromList('$value'.codeUnits);

/// [count] writes of one small object each under keys of its own, from a
/// backend of its own on [root], which [open] builds when given; answers the
/// rev (the etag) of each, as `head` reported it right after the write.
Future<List<String>> runClockWriter({
  required String root,
  required int writer,
  required int count,
  FileSystemBackend Function(String root)? open,
}) async {
  final backend = open?.call(root) ?? FileSystemBackend(root);
  final revs = <String>[];
  final body = Uint8List.fromList([1, 2, 3, 4]);
  try {
    for (var i = 0; i < count; i++) {
      final key = 'clock/w$writer-$i';
      await backend.write(key, body);
      revs.add((await backend.head(key))!.etag!);
    }
  } finally {
    await backend.dispose();
  }
  return revs;
}
