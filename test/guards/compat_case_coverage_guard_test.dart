/// Counts the cases the committed compat fixtures hold. Each committed run is drawn
/// again from its seed by the mix its api, stack and seed name, for
/// [fixtureTotalOps] ops: the release wrote ops 0 to 149 (the committed JSON), and
/// today's battery continues the same seed from op 150. A case that no committed run holds fails this guard,
/// so a missed case is a red test, never an assumption.
///
/// A row names the stack its case belongs to. `chunked` takes the release's 64 KiB
/// chunk; `chunked64` and `chunkedEncrypted` take a 64-byte chunk.
library;

import 'dart:io';

import 'package:test/test.dart';

import '../../tool/compat/core/fixture_plan.dart';
import '../../tool/compat/core/fixture_stacks.dart';
import '../../tool/compat/core/ops.dart';
import '../../tool/compat/core/web_encrypted_plan.dart';
import '../../tool/compat/sealed/sealed_plan.dart'
    show sealedNativeStacks, sealedWebStack;

/// One committed run: the stack its fixture was written under, and its ops.
final class _Run {
  const _Run(this.stack, this.ops);

  final String stack;
  final List<Op> ops;
}

/// A write of a run: its key, its body size, whether it streams, and its index.
typedef _Write = ({String key, int size, bool streamed, int index});

List<_Write> _writes(List<Op> ops) {
  final writes = <_Write>[];
  for (var i = 0; i < ops.length; i++) {
    switch (ops[i]) {
      case WriteOp(:final key, :final size):
        writes.add((key: key, size: size, streamed: false, index: i));
      case WriteStreamOp(:final key, :final size):
        writes.add((key: key, size: size, streamed: true, index: i));
      case ReadOp() ||
          HeadOp() ||
          DeleteOp() ||
          CopyOp() ||
          MoveOp() ||
          ReplaceMetadataOp() ||
          ListKeysOp():
    }
  }
  return writes;
}

/// The keys the store holds before each op: `before[i]` is the set before op i.
List<Set<String>> _liveBefore(List<Op> ops) {
  final live = <String>{};
  final before = <Set<String>>[];
  for (final op in ops) {
    before.add({...live});
    switch (op) {
      case WriteOp(:final key) || WriteStreamOp(:final key):
        live.add(key);
      case CopyOp(:final to):
        live.add(to);
      case MoveOp(:final from, :final to):
        live.remove(from);
        live.add(to);
      case DeleteOp(:final key):
        live.remove(key);
      case ReadOp() || HeadOp() || ReplaceMetadataOp() || ListKeysOp():
    }
  }
  return before;
}

bool _anyWrite(_Run run, bool Function(_Write) test) =>
    _writes(run.ops).any(test);

/// Whether an op at or after the drain satisfies [test]. Today's code opens the
/// store at op [fixtureReleaseOps], so these ops run after the drain.
bool _afterDrain(_Run run, bool Function(Op op, Set<String> live) test) {
  final before = _liveBefore(run.ops);
  for (var i = fixtureReleaseOps; i < run.ops.length; i++) {
    if (test(run.ops[i], before[i])) return true;
  }
  return false;
}

bool _onChunkLayer(_Run run) => run.stack.startsWith('chunked');

/// The target key of a write, copy or move, or null for any other op.
String? _targetOf(Op op) => switch (op) {
  WriteOp(:final key) => key,
  WriteStreamOp(:final key) => key,
  CopyOp(:final to) => to,
  MoveOp(:final to) => to,
  _ => null,
};

bool _childPair(_Run run) {
  final keys = {for (final w in _writes(run.ops)) w.key};
  return keys.any((key) => keys.any((other) => other.startsWith('$key/')));
}

bool _beginsWith(_Run run) {
  final keys = {for (final w in _writes(run.ops)) w.key};
  return keys.any(
    (key) => keys.any(
      (other) =>
          other != key && other.startsWith(key) && !other.startsWith('$key/'),
    ),
  );
}

/// One case of the coverage table: [name] says what it proves, and [holds] says
/// whether one committed run holds it.
final class _Case {
  const _Case(this.name, this.holds);

  final String name;
  final bool Function(_Run run) holds;
}

final List<_Case> _cases = [
  // Any stack: the shapes of keys and bodies the store splits and escapes.
  _Case('empty body (0 bytes)', (r) => _anyWrite(r, (w) => w.size == 0)),
  _Case('one part: a 1-byte body', (r) => _anyWrite(r, (w) => w.size == 1)),
  _Case(
    'escaped key: a key with a dot, dash or underscore',
    (r) => _anyWrite(r, (w) => RegExp(r'[._-]').hasMatch(w.key)),
  ),
  _Case(
    'upper-case key',
    (r) => _anyWrite(r, (w) => w.key != w.key.toLowerCase()),
  ),
  _Case(
    'a key that is a path prefix of another (a and a/b) in one run',
    _childPair,
  ),
  _Case('a key that begins with another (a and a.b) in one run', _beginsWith),
  // The encrypted stack: streamed writes through the encryption layer.
  _Case(
    'encrypted streamed: a writeStream on the encrypted stack',
    (r) => r.stack == 'encrypted' && _anyWrite(r, (w) => w.streamed),
  ),
  // The chunk layer under encryption, as the old `encrypted-fs` stores were layered.
  _Case(
    'chunk layer under encryption: a chunkedEncrypted stack',
    (r) => r.stack == 'chunkedEncrypted',
  ),
  _Case(
    'encrypted streamed on the chunk layer: a writeStream on chunkedEncrypted',
    (r) => r.stack == 'chunkedEncrypted' && _anyWrite(r, (w) => w.streamed),
  ),
  // The release's 64 KiB default chunk, on the chunked stack.
  _Case(
    '64 KiB chunks: one full chunk (65536 bytes), chunked stack',
    (r) => r.stack == 'chunked' && _anyWrite(r, (w) => w.size == 65536),
  ),
  _Case(
    '64 KiB chunks: 2 chunks, one byte under (131071 bytes), chunked stack',
    (r) => r.stack == 'chunked' && _anyWrite(r, (w) => w.size == 131071),
  ),
  _Case(
    '64 KiB chunks: 2 full chunks (131072 bytes), chunked stack',
    (r) => r.stack == 'chunked' && _anyWrite(r, (w) => w.size == 131072),
  ),
  _Case(
    '64 KiB chunks: 2 chunks, one byte over (131073 bytes), chunked stack',
    (r) => r.stack == 'chunked' && _anyWrite(r, (w) => w.size == 131073),
  ),
  _Case(
    'many parts: a body over 3 chunks of 64 KiB (196609 bytes), chunked stack',
    (r) => r.stack == 'chunked' && _anyWrite(r, (w) => w.size > 196608),
  ),
  // A caller of 1.0.0 chose a 64-byte chunk: the stack proves the size is read
  // from the store. Its rows are the sizes around one, two and three chunks.
  _Case(
    '64-byte chunks: one full chunk (64 bytes), chunked64 stack',
    (r) => r.stack == 'chunked64' && _anyWrite(r, (w) => w.size == 64),
  ),
  _Case(
    '64-byte chunks: one byte under 2 chunks (127 bytes), chunked64 stack',
    (r) => r.stack == 'chunked64' && _anyWrite(r, (w) => w.size == 127),
  ),
  _Case(
    '64-byte chunks: 2 full chunks (128 bytes), chunked64 stack',
    (r) => r.stack == 'chunked64' && _anyWrite(r, (w) => w.size == 128),
  ),
  _Case(
    '64-byte chunks: one byte over 2 chunks (129 bytes), chunked64 stack',
    (r) => r.stack == 'chunked64' && _anyWrite(r, (w) => w.size == 129),
  ),
  _Case(
    '64-byte chunks: one byte under 3 chunks (191 bytes), chunked64 stack',
    (r) => r.stack == 'chunked64' && _anyWrite(r, (w) => w.size == 191),
  ),
  _Case(
    '64-byte chunks: 3 full chunks (192 bytes), chunked64 stack',
    (r) => r.stack == 'chunked64' && _anyWrite(r, (w) => w.size == 192),
  ),
  _Case(
    '64-byte chunks: one byte over 3 chunks (193 bytes), chunked64 stack',
    (r) => r.stack == 'chunked64' && _anyWrite(r, (w) => w.size == 193),
  ),
  // Today continues each seed from op 150, on the chunk layer.
  _Case(
    'after the drain: a write, writeStream, copy or move, chunk layer',
    (r) =>
        _onChunkLayer(r) &&
        _afterDrain(
          r,
          (op, _) =>
              op is WriteOp ||
              op is WriteStreamOp ||
              op is CopyOp ||
              op is MoveOp,
        ),
  ),
  _Case(
    'after the drain: a write, copy or move onto a path child or parent of a '
    'live key (the refusals), chunk layer',
    (r) =>
        _onChunkLayer(r) &&
        _afterDrain(r, (op, live) {
          final target = _targetOf(op);
          if (target == null) return false;
          return live.any(
            (key) =>
                key != target &&
                (target.startsWith('$key/') || key.startsWith('$target/')),
          );
        }),
  ),
  _Case(
    'after the drain: replaceMetadata of a live key with a child key '
    '(a and a/b), chunk layer',
    (r) =>
        _onChunkLayer(r) &&
        _afterDrain(
          r,
          (op, live) =>
              op is ReplaceMetadataOp &&
              live.any((key) => key.startsWith('${op.key}/')),
        ),
  ),
  _Case(
    'after the drain: replaceMetadata of a live key, chunk layer',
    (r) =>
        _onChunkLayer(r) &&
        _afterDrain(
          r,
          (op, live) => op is ReplaceMetadataOp && live.contains(op.key),
        ),
  ),
];

/// The runs of every committed fixture under `test/fixtures/compat/`, each drawn
/// again from its seed by the mix its api, stack and seed name.
List<_Run> _committedRuns() {
  final runs = <_Run>[];
  final pattern = RegExp(r'seed_(\d+)\.json$');
  final files = Directory('test/fixtures/compat')
      .listSync(recursive: true)
      .whereType<File>();
  for (final file in files) {
    final match = pattern.firstMatch(file.path);
    if (match == null) continue;
    final seed = int.parse(match.group(1)!);
    final parts = file.path.split('/');
    final stack = parts[parts.length - 2];
    // The stores of sealed objects hold a plan of their own, and no ops.
    if (stack == sealedWebStack || sealedNativeStacks.contains(stack)) continue;
    final api = compatTags[parts[parts.length - 3]]!.api;
    // The encrypted web runs are planned, not seeded; the raw web run has no ops.
    final ops = switch (stack) {
      'webEncrypted' => webEncryptedPlan(seed),
      'webRaw' => const <Op>[],
      _ => generateOps(seed, fixtureTotalOps, mix: opMixOf(api, stack, seed)),
    };
    runs.add(_Run(stack, ops));
  }
  return runs;
}

void main() {
  test('every case of the coverage table is held by a committed fixture', () {
    final runs = _committedRuns();
    expect(runs, isNotEmpty, reason: 'no committed compat fixture found');

    final missing = <String>[];
    final report = StringBuffer('committed runs: ${runs.length}\n');
    for (final kase in _cases) {
      final count = runs.where(kase.holds).length;
      report.writeln('${count.toString().padLeft(3)} runs  ${kase.name}');
      if (count == 0) missing.add(kase.name);
    }
    stdout.write(report);
    expect(
      missing,
      isEmpty,
      reason: 'no committed fixture holds these cases:\n${missing.join('\n')}',
    );
  });

  test('every row of the encrypted web table is held by a committed run', () {
    final runs = _committedRuns()
        .where((run) => run.stack == 'webEncrypted')
        .toList();
    expect(runs, isNotEmpty, reason: 'no committed encrypted web run');
    final missing = <String>[];
    final report = StringBuffer('encrypted web runs: ${runs.length}\n');
    for (final (name, holds) in webEncryptedCases) {
      final count = runs.where((run) => holds(run.ops)).length;
      report.writeln('${count.toString().padLeft(3)} runs  $name');
      if (count == 0) missing.add(name);
    }
    stdout.write(report);
    expect(
      missing,
      isEmpty,
      reason: 'no committed encrypted web run holds:\n${missing.join('\n')}',
    );
  });
}
