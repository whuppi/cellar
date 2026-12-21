/// The IndexedDB dump codec, pure Dart: every type cellar stores round-trips,
/// a tiny document is pinned as text, and each refusal names what it refuses.
/// Every runner holds it.
library;

import 'dart:typed_data';

import 'package:test/test.dart';

import '../../tool/compat/core/idb_dump.dart';
import '../harness/timeouts.dart';

/// The document of one database with one store and one row, as text.
const String _pinnedDocument =
    '{"cellarIdbDump":1,"databases":[{"name":"demo","version":2,"stores":[{"name":"objects","keyPath":null,"autoIncrement":false,"indexes":[],"rows":[{"key":{"t":"str","v":"a"},"value":{"t":"map","v":{"n":{"t":"num","v":"1"}}}}]}]}]}';

DumpDatabase _demo(Object? value) => DumpDatabase(
  name: 'demo',
  version: 2,
  stores: [
    DumpStore(
      name: 'objects',
      keyPath: null,
      autoIncrement: false,
      indexes: const [],
      rows: [DumpRow('a', value)],
    ),
  ],
);

void registerIdbDumpCodecTests() {
  group('the IndexedDB dump codec', () {
    test('every type cellar stores round-trips exactly', () {
      final values = <Object?>[
        null,
        true,
        false,
        'text',
        '',
        0,
        -7,
        1.5,
        -0.0,
        double.nan,
        double.infinity,
        9007199254740992.0,
        [
          1,
          'two',
          null,
          [3],
        ],
        {
          'a': 1,
          'b': 'x',
          'c': {'d': true},
        },
        IdbBlob(Uint8List.fromList([0, 1, 255]), 'image/png'),
      ];
      for (final value in values) {
        final decoded = decodeIdbValue(encodeIdbValue(value));
        if (value is double && value.isNaN) {
          expect((decoded as double).isNaN, isTrue);
        } else if (value is IdbBlob) {
          final blob = decoded as IdbBlob;
          expect(blob.bytes, value.bytes);
          expect(blob.type, value.type);
        } else {
          expect(decoded, value, reason: 'round trip of $value');
        }
      }
      final zero = decodeIdbValue(encodeIdbValue(-0.0)) as double;
      expect(zero.isNegative, isTrue, reason: '-0.0 keeps its sign');
    }, timeout: t(10));

    test('a tiny document is pinned as text', () {
      expect(
        encodeIdbDump([
          _demo({'n': 1}),
        ]),
        _pinnedDocument,
      );
      final decoded = decodeIdbDump(_pinnedDocument).single;
      expect(decoded.name, 'demo');
      expect(decoded.stores.single.rows.single.key, 'a');
    }, timeout: t(10));

    test('a value cellar does not store is refused when written', () {
      expect(() => encodeIdbValue(DateTime.utc(2026)), throwsArgumentError);
      expect(() => encodeIdbValue({1: 'a'}), throwsArgumentError);
    });

    test('a document this build does not read is refused when read', () {
      expect(
        () => decodeIdbDump('{"cellarIdbDump":2,"databases":[]}'),
        throwsFormatException,
      );
      expect(
        () => decodeIdbValue({'t': 'date', 'v': 0}),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('unknown tag "date"'),
          ),
        ),
      );
    });
  });
}
