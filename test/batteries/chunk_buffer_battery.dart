import 'dart:typed_data';

import 'package:cellar/src/foundation/bytes_in_turns.dart';
import 'package:cellar/src/foundation/chunk_buffer/chunk_buffer.dart';
import 'package:test/test.dart';

import '../harness/timeouts.dart';

/// The chunk buffer seam: whatever kind of list an event is, a fill puts its
/// bytes where they belong, and nothing else changes.
void runChunkBufferBattery() {
  group('the chunk buffer', () {
    test('a new one has its length, and holds zeros', () {
      expect(newChunkBuffer(0), isEmpty);
      expect(newChunkBuffer(5), [0, 0, 0, 0, 0]);
    }, timeout: t(10));

    final bytes = [for (var i = 0; i < 40; i++) (i * 7 + 200) & 0xFF];
    final platformMade = newChunkBuffer(40)..setAll(0, bytes);
    final events = <String, List<int>>{
      'a list Dart made': Uint8List.fromList(bytes),
      'a list the platform made': platformMade,
      'a view of a list Dart made': Uint8List.sublistView(
        Uint8List.fromList([1, 2, 3, ...bytes, 4]),
        3,
        43,
      ),
      'a view of a list the platform made': Uint8List.sublistView(
        newChunkBuffer(44)..setAll(3, bytes),
        3,
        43,
      ),
      'an unmodifiable view of a list Dart made': Uint8List.fromList(bytes)
          .asUnmodifiableView(),
      'an unmodifiable view of a list the platform made': platformMade
          .asUnmodifiableView(),
      'a plain list': bytes,
      'a plain list that cannot grow': List<int>.unmodifiable(bytes),
    };
    for (final MapEntry(key: name, value: event) in events.entries) {
      test('a fill from $name', () {
        for (final (at, start, count) in [
          (0, 0, 40),
          (10, 0, 40),
          (0, 7, 20),
          (9, 7, 20),
          (49, 39, 1),
          (50, 40, 0),
          (0, 0, 0),
        ]) {
          final buffer = newChunkBuffer(50)..fillRange(0, 50, 0xEE);
          fillChunkBuffer(buffer, at, event, start, count);
          expect(buffer, [
            for (var i = 0; i < at; i++) 0xEE,
            ...bytes.sublist(start, start + count),
            for (var i = at + count; i < 50; i++) 0xEE,
          ], reason: '$count bytes from $start to $at');
        }
        expect(event, bytes, reason: 'the event is left as it was');
      }, timeout: t(10));
    }

    test('a copy and a join are of the maker of what they copy', () async {
      for (final list in [Uint8List.fromList(bytes), platformMade]) {
        final made = isPlatformMade(list);
        final copy = await copyInTurns(list, 3, 30, null);
        expect(copy, bytes.sublist(3, 30));
        expect(isPlatformMade(copy), made);
        final joined = await joinInTurns([list, Uint8List.fromList(bytes)]);
        expect(joined, [...bytes, ...bytes]);
        expect(isPlatformMade(joined), made);
      }
    }, timeout: t(10));

    test('a fill keeps no hold of the event', () {
      for (final event in [Uint8List.fromList(bytes), newChunkBuffer(40)]) {
        event.setAll(0, bytes);
        final buffer = newChunkBuffer(40);
        fillChunkBuffer(buffer, 0, event, 0, 40);
        event.fillRange(0, 40, 0);
        expect(buffer, bytes);
      }
    }, timeout: t(10));
  });
}
