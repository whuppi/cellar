import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/backend.dart';

import 'package:cellar/src/testing/kit/expect.dart';
import 'package:cellar/src/testing/kit/suite.dart';
import 'package:cellar/src/testing/storage_backend/fixture_bytes.dart';

/// The round trips, and the operations that run together or are cancelled.
void roundTripLaw(Suite s, StorageBackend Function() backend) {
  final expect = s.expect;
  // ── Round-trip ──────────────────────────────────────────────────────
  s.group('round-trip', () {
    s.check('write then read returns the same bytes', () async {
      final data = bytes('hello world');
      await backend().write('a/b', data);
      expect(await backend().read('a/b'), equals(data));
    });

    s.check('empty object round-trips', () async {
      await backend().write('empty', Uint8List(0));
      expect(await backend().read('empty'), isEmpty);
      expect((await backend().head('empty'))!.size, 0);
    });

    s.check('multi-chunk object round-trips (200 KiB)', () async {
      final data = sized(200 * 1024);
      await backend().write('big', data);
      expect(await backend().read('big'), equals(data));
      expect((await backend().head('big'))!.size, data.length);
    });

    s.check('writeStream then readStream returns the same bytes', () async {
      final data = sized(200 * 1024);
      await backend().writeStream('s', Stream<List<int>>.value(data));
      expect(await drain(backend().readStream('s')), equals(data));
    });

    s.check('writeStream takes a stream of a narrower type, a '
        'Stream<Uint8List>', () async {
      final data = sized(200 * 1024);
      // A Dart stream keeps its own type: a `transform` of it is checked against
      // that type, not against the parameter's.
      Stream<Uint8List> narrower() async* {
        for (var at = 0; at < data.length; at += 64 * 1024) {
          final end = at + 64 * 1024;
          yield Uint8List.sublistView(
            data,
            at,
            end < data.length ? end : data.length,
          );
        }
      }

      await backend().writeStream('narrower', narrower());
      expect(await backend().read('narrower'), equals(data));
    });

    s.check('a stream that fills one buffer again for each chunk stores the '
        'bytes each chunk had', () async {
      // No two chunks are alike, so a buffer that is kept shows.
      final data = Uint8List.fromList([
        for (var chunk = 0; chunk < 10; chunk++)
          for (var i = 0; i < 1024; i++) (chunk * 17 + i) & 0xFF,
      ]);
      Stream<List<int>> refilled() async* {
        final buffer = Uint8List(1024);
        for (var at = 0; at < data.length; at += buffer.length) {
          buffer.setRange(0, buffer.length, data, at);
          yield buffer;
        }
      }

      await backend().writeStream('refilled', refilled());
      expect(await backend().read('refilled'), equals(data));
    });

    s.check('overwrite replaces the prior content', () async {
      await backend().write('k', bytes('first'));
      await backend().write('k', bytes('second'));
      expect(await backend().read('k'), equals(bytes('second')));
    });
  });

  // ── Concurrency + cancellation ──────────────────────────────────────
  s.group('concurrent and cancelled operations', () {
    s.check('parallel writes to distinct keys all land intact', () async {
      await Future.wait([
        for (var i = 0; i < 8; i++)
          backend().write('par/$i', sized(10 * 1024 + i)),
      ]);
      for (var i = 0; i < 8; i++) {
        expect(await backend().read('par/$i'), equals(sized(10 * 1024 + i)));
      }
    });

    s.check('cancelling a readStream mid-flight corrupts nothing', () async {
      final data = sized(200 * 1024);
      await backend().write('c', data);
      // Take the first event, then cancel the subscription.
      final first = await backend().readStream('c').first;
      expect(first, isNotEmpty);
      // The object must be fully readable afterwards.
      expect(await backend().read('c'), equals(data));
    });
  });
}
