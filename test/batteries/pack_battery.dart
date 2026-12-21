/// The pack format, pure Dart: the round trip, the pinned bytes of a small pack,
/// and each refusal of [decodePack]. Every runner holds it, so the browser pins
/// the same bytes the VM writes.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:test/test.dart';

import '../../tool/compat/core/pack.dart';
import '../harness/timeouts.dart';

/// The pack of two files and a folder with fixed times, as hex.
const String _pinnedHex =
    '43454c4c41525041434b0a010100000001610006475ef64cf3400000000007612f782e'
    '7478740006475ef64ed581000000000000000301020300000000016200000000000000'
    '000000000000000000ff';

Uint8List _hexBytes(String hex) => Uint8List.fromList([
  for (var i = 0; i < hex.length; i += 2)
    int.parse(hex.substring(i, i + 2), radix: 16),
]);

String _hex(Uint8List bytes) =>
    [for (final byte in bytes) byte.toRadixString(16).padLeft(2, '0')].join();

/// The pack of the pinned entries.
Uint8List _pinnedPack() => encodePack([
  PackEntry.file('a/x.txt', 1767323045123457, Uint8List.fromList([1, 2, 3])),
  PackEntry.file('b', 0, Uint8List(0)),
  PackEntry.folder('a', 1767323045000000),
]);

/// A pack written by hand, so a refusal can be made that [encodePack] refuses.
Uint8List _raw(List<int> entries) =>
    Uint8List.fromList([...utf8.encode('CELLARPACK\n'), 1, ...entries, 255]);

/// One entry written by hand: a kind, a path, a zero time and, for a file, its
/// size and bytes.
List<int> _rawEntry(int kind, String path, {List<int> body = const []}) {
  final pathBytes = utf8.encode(path);
  return [
    kind,
    0,
    0,
    0,
    pathBytes.length,
    ...pathBytes,
    ...List.filled(8, 0),
    if (kind == 0) ...[...List.filled(7, 0), body.length, ...body],
  ];
}

void registerPackTests() {
  group('the pack format', () {
    test('a pack decodes to the entries it encoded, sorted by path', () {
      final entries = decodePack(_pinnedPack());
      expect([for (final e in entries) e.path], ['a', 'a/x.txt', 'b']);
      expect(entries[0].isFolder, isTrue);
      expect(entries[1].bytes, [1, 2, 3]);
      expect(entries[1].modifiedMicros, 1767323045123457);
      expect(entries[2].bytes, isEmpty);
    }, timeout: t(10));

    test('the pinned bytes of a small pack are the same on every compiler', () {
      expect(_hex(_pinnedPack()), _pinnedHex);
      expect(decodePack(_hexBytes(_pinnedHex)), hasLength(3));
    }, timeout: t(10));

    test('a bad magic is refused at offset 0', () {
      final bytes = _pinnedPack()..[0] = 0x58;
      expect(
        () => decodePack(bytes),
        throwsA(
          isA<FormatException>()
              .having((e) => e.message, 'message', contains('bad magic'))
              .having((e) => e.offset, 'offset', 0),
        ),
      );
    });

    test('an unknown version is refused at offset 11', () {
      final bytes = _pinnedPack()..[11] = 2;
      expect(
        () => decodePack(bytes),
        throwsA(
          isA<FormatException>()
              .having((e) => e.message, 'message', contains('version 2'))
              .having((e) => e.offset, 'offset', 11),
        ),
      );
    });

    test('a truncated entry is refused', () {
      final bytes = _pinnedPack().sublist(0, _pinnedPack().length - 3);
      expect(
        () => decodePack(bytes),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('truncated'),
          ),
        ),
      );
    });

    test('bytes after the end are refused', () {
      final bytes = Uint8List.fromList([..._pinnedPack(), 0]);
      expect(
        () => decodePack(bytes),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('after the end'),
          ),
        ),
      );
    });

    test('a path with a .. segment or an absolute path is refused', () {
      expect(
        () => decodePack(_raw(_rawEntry(0, '..'))),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('.. segment'),
          ),
        ),
      );
      expect(
        () => decodePack(_raw(_rawEntry(0, '/a'))),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('absolute'),
          ),
        ),
      );
    });

    test('a duplicate or out-of-order path is refused', () {
      expect(
        () => decodePack(_raw([..._rawEntry(0, 'a'), ..._rawEntry(0, 'a')])),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('duplicate or out of order'),
          ),
        ),
      );
      expect(
        () => decodePack(_raw([..._rawEntry(0, 'b'), ..._rawEntry(0, 'a')])),
        throwsA(isA<FormatException>()),
      );
    });

    test('an unknown entry kind is refused', () {
      expect(
        () => decodePack(_raw(_rawEntry(7, 'a'))),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('unknown entry kind 7'),
          ),
        ),
      );
    });

    test('encoding refuses a duplicate path', () {
      expect(
        () => encodePack([
          const PackEntry.folder('a', 0),
          const PackEntry.folder('a', 0),
        ]),
        throwsArgumentError,
      );
    });
  });
}
