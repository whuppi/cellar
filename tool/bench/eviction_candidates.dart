// A timing measurement of EvictionCandidates over 200,000 entries offered
// newest first: not a law, so it is not a test and runs in no test lane.
//
// Run it with `dart run tool/bench/eviction_candidates.dart`. It prints the
// fastest of five runs for capacity 64 and 8192, in microseconds.
import 'package:cellar/cellar.dart';
import 'package:cellar/src/cellar/lifecycle/eviction_candidates.dart'
    show EvictionCandidates;

void main() {
  final entries = [
    for (var i = 199999; i >= 0; i--)
      ObjectEntry(
        key: 'k$i',
        storedBytes: 10,
        lastModified: DateTime.utc(2020).add(Duration(seconds: i)),
      ),
  ];

  int fastest(int capacity) {
    int? best;
    for (var sample = 0; sample < 5; sample++) {
      final clock = Stopwatch()..start();
      final set = EvictionCandidates(capacity);
      for (final entry in entries) {
        if (set.wouldTake(entry)) set.add(entry);
      }
      set.finish();
      var taken = 0;
      while (set.isNotEmpty) {
        set.takeOldest();
        taken++;
      }
      clock.stop();
      if (taken != capacity || set.largestHeld != capacity) {
        throw StateError(
          'capacity $capacity held ${set.largestHeld}, took $taken',
        );
      }
      final took = clock.elapsedMicroseconds;
      if (best == null || took < best) best = took;
    }
    return best!;
  }

  final small = fastest(64);
  final large = fastest(8192);
  print('capacity 64: $small us');
  print('capacity 8192: $large us');
  print('ratio: ${(large / small).toStringAsFixed(1)}x');
}
