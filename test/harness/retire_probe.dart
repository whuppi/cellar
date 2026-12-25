/// Enumerates what a power cut may keep of one act: every subset of the name
/// changes the act left pending on a disk whose flush only orders
/// ([FlushModel.barrier]).
library;

import 'volatile_file_system.dart';

/// How a state broke the promise that an object stays whole.
enum Loss {
  /// No place holds a body that was ever written.
  body,

  /// A body is whole, without the metadata it was written with.
  metadata,
}

/// Runs [act] over the disk [arrange] made, then opens the disk that every
/// subset of its name changes leaves. [lost] opens one such disk and answers
/// what is lost there, or null.
///
/// One pass over the finished act covers every kill point: a kill leaves a
/// prefix of the same changes, and each subset of a prefix is a subset of the
/// whole. A part written body is named by nothing, so it is not a state of its
/// own. Changes inside `.cellar` (locks, owners, the clock) are kept in every
/// state and are not counted.
///
/// Every state is read twice: with a folder flush that orders nothing, as the
/// batteries' model has it, and with one that is a barrier for names too. The
/// second set is a subset of the first.
Future<String> probeRetire({
  required String label,
  required Future<VolatileFileSystem> Function() arrange,
  required Future<void> Function(VolatileFileSystem disk) act,
  required Future<Loss?> Function(VolatileFileSystem disk) lost,
}) async {
  final disk = await arrange();
  disk.settle();
  disk.trace.clear();
  await act(disk);
  bool relevant(String folder) => !folder.contains('/.cellar');
  final free = disk.nameChanges(relevant: relevant, ordered: false);
  final ordered = disk.nameChanges(relevant: relevant, ordered: true);
  final count = free.changes.length;
  final row = <int>[0, 0, 0, 0, 0, 0];
  final seen = <String>{};
  for (var mask = 0; mask < 1 << count; mask++) {
    final state = free.cut(mask);
    if (state == null) continue;
    final what = await lost(state);
    final inOrder = ordered.cut(mask) != null;
    for (final (at, counts) in [(0, true), (3, inOrder)]) {
      if (!counts) continue;
      row[at]++;
      if (what == Loss.body) row[at + 1]++;
      if (what == Loss.metadata) row[at + 2]++;
    }
    if (inOrder && what != null) {
      seen.add(
        '    ${what.name} lost with only these kept: '
        '${[for (var i = 0; i < count; i++)
          if (mask >> i & 1 == 1) free.changes[i].words]}',
      );
    }
  }
  String short(String line) => line.replaceAllMapped(
    RegExp(r'\.cellar_write\.[0-9a-f]{16}0*([0-9a-f]+)'),
    (m) => 'temp${m[1]}',
  );
  return [
    'ROW | $label | ${row.join(' | ')} |',
    for (final line in disk.trace)
      if (!line.contains('.cellar/')) '  ${short(line)}',
    ...seen.map(short),
  ].join('\n');
}
