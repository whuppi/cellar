/// Enumerates what a power cut may keep of a "copy, then retire the source":
/// every subset of the name changes the act left pending on a disk whose flush
/// only orders a file's bytes ([FlushModel.barrier]).
library;

import 'volatile_file_system.dart';

/// Runs [act] over the disk [arrange] made and settled, then opens the disk
/// that every subset of its name changes leaves. [lost] opens one such disk and
/// answers why the object cannot be read whole from either place, or null.
///
/// One pass over the finished act covers every kill point: a kill leaves a
/// prefix of the same changes, and each subset of a prefix is a subset of the
/// whole. A part written body is named by nothing, so it is not a state of its
/// own.
///
/// A loss is explained by pairs: a change that the cut undid and whose return
/// saves the object, with a later change that survived and whose loss saves it
/// too. Changes inside `.cellar` (locks, owners, the clock) are kept in every
/// state and are not counted.
Future<String> probeRetire({
  required String label,
  required Future<VolatileFileSystem> Function() arrange,
  required Future<void> Function(VolatileFileSystem disk) act,
  required Future<String?> Function(VolatileFileSystem disk) lost,
}) async {
  final disk = await arrange();
  disk.settle();
  await act(disk);
  final names = disk.nameChanges(
    relevant: (folder) => !folder.contains('/.cellar'),
  );
  final count = names.changes.length;
  final why = <int, String?>{};
  for (var mask = 0; mask < 1 << count; mask++) {
    final state = names.cut(mask);
    if (state != null) why[mask] = await lost(state);
  }
  final losses = [
    for (final entry in why.entries)
      if (entry.value != null) entry.key,
  ];
  String of(int i) => '${names.changes[i].folder}: ${names.changes[i].words}';
  final pairs = <String, int>{};
  var unexplained = 0;
  for (final mask in losses) {
    var found = false;
    for (var u = 0; u < count; u++) {
      final back = mask | 1 << u;
      if (mask >> u & 1 == 1 || !why.containsKey(back) || why[back] != null) {
        continue;
      }
      for (var k = 0; k < count; k++) {
        final without = mask & ~(1 << k);
        if (mask >> k & 1 == 0 ||
            !why.containsKey(without) ||
            why[without] != null) {
          continue;
        }
        found = true;
        final where = names.changes[u].folder == names.changes[k].folder
            ? 'one folder'
            : 'two folders';
        final line = '[$where] undone "${of(u)}", survived "${of(k)}"';
        pairs[line] = (pairs[line] ?? 0) + 1;
      }
    }
    if (!found) unexplained++;
  }
  final kinds = <String, int>{};
  for (final mask in losses) {
    kinds[why[mask]!] = (kinds[why[mask]!] ?? 0) + 1;
  }
  final out = StringBuffer()
    ..writeln(
      'PROBE $label: $count name changes, ${why.length} states, '
      '${losses.length} lost, $unexplained not explained by one pair',
    );
  for (var i = 0; i < count; i++) {
    out.writeln('  change $i ${of(i)}');
  }
  for (final kind in kinds.keys) {
    final of = [
      for (final m in losses)
        if (why[m] == kind) m,
    ];
    final apart = [
      for (var i = 0; i < count; i++)
        for (var j = i; j < count; j++)
          if (!of.any((m) => m >> i & 1 == 1 && m >> j & 1 == 1)) '$i+$j',
    ];
    var needs = 0;
    for (var i = 0; i < count; i++) {
      if (of.every((m) => m >> i & 1 == 1)) needs |= 1 << i;
    }
    final fewest = of.reduce((a, b) => _bits(a) <= _bits(b) ? a : b);
    out.writeln(
      '  $kind: never with changes $apart kept; always with '
      '${_list(needs)} kept; the smallest keeps ${_list(fewest)}',
    );
  }
  kinds.forEach((kind, n) => out.writeln('  $n x $kind'));
  (pairs.entries.toList()..sort((a, b) => b.value - a.value)).forEach(
    (pair) => out.writeln('  ${pair.value} x ${pair.key}'),
  );
  return out.toString();
}

int _bits(int mask) => mask.toRadixString(2).replaceAll('0', '').length;

List<int> _list(int mask) => [
  for (var i = 0; i < mask.bitLength; i++)
    if (mask >> i & 1 == 1) i,
];
