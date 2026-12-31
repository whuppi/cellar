import 'dart:math';

import 'package:cellar/src/foundation/event_loop/loop_share.dart';

/// How many items one run holds: few enough that the sort of a run is far
/// under a millisecond.
const int sortRunLength = 1024;

/// The items of [items] in the order of [compare], in a new list. Between two
/// runs, and while they are merged, the event loop takes a turn when one is
/// due. Two items that [compare] calls equal keep no order.
Future<List<T>> sortInTurns<T>(
  List<T> items,
  int Function(T a, T b) compare,
) async {
  final runs = <List<T>>[];
  for (var at = 0; at < items.length; at += sortRunLength) {
    runs.add(
      items.sublist(at, min(at + sortRunLength, items.length))..sort(compare),
    );
    if (LoopShare.due() case final turn?) await turn;
  }
  return mergeInTurns(runs, compare);
}

/// The items of [runs], each of them sorted by [compare], as one sorted list.
Future<List<T>> mergeInTurns<T>(
  List<List<T>> runs,
  int Function(T a, T b) compare,
) async {
  if (runs.isEmpty) return [];
  var from = runs;
  while (from.length > 1) {
    final to = <List<T>>[];
    for (var i = 0; i + 1 < from.length; i += 2) {
      to.add(await _merged(from[i], from[i + 1], compare));
    }
    if (from.length.isOdd) to.add(from.last);
    from = to;
  }
  return from.single;
}

Future<List<T>> _merged<T>(
  List<T> a,
  List<T> b,
  int Function(T a, T b) compare,
) async {
  final out = <T>[];
  var i = 0;
  var j = 0;
  // The rest of a run whose fellow has ended goes the same way: of names that came
  // in order it is half of all of them.
  while (i < a.length || j < b.length) {
    final fromA = j == b.length || i < a.length && compare(a[i], b[j]) <= 0;
    out.add(fromA ? a[i++] : b[j++]);
    if (LoopShare.dueAt(out.length) case final turn?) await turn;
  }
  return out;
}
