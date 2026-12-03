import 'package:cellar/src/decorators/chunked/chunk_records.dart';
import 'package:test/test.dart';

/// Which backing records the chunked layer takes for an object's own.
void runChunkRecordsBattery() {
  group('chunkRecordsOf', () {
    List<String> keysOf(String key, List<String> recordKeys) => [
      for (final r in chunkRecordsOf(key, recordKeys)) r.recordKey,
    ];

    test('takes every chunk record of the key, with generation and index', () {
      final records = chunkRecordsOf('a', [
        'a__g0__c0',
        'a__g0__c1',
        'a__g12__c3',
        'a__manifest',
      ]);
      expect(records, [
        (recordKey: 'a__g0__c0', generation: 0, index: 0),
        (recordKey: 'a__g0__c1', generation: 0, index: 1),
        (recordKey: 'a__g12__c3', generation: 12, index: 3),
      ]);
    });

    test('leaves the records of a key that begins with the key and __g', () {
      expect(
        keysOf('a', [
          'a__gallery__manifest',
          'a__gallery__g0__c0',
          'a__g0__c0__manifest',
          'a__g0__c0__g0__c0',
          'a__g0__g1__c2',
        ]),
        isEmpty,
      );
    });

    test('leaves the records of another key and a different case', () {
      expect(keysOf('a', ['b__g0__c0', 'A__g0__c0', 'xa__g0__c0']), isEmpty);
    });

    test('takes nothing that is not exactly generation and index', () {
      expect(
        keysOf('a', [
          'a__g__c0',
          'a__g0__c',
          'a__g0__c0x',
          'a__g0x__c0',
          'a__g-1__c0',
          'a__g+1__c0',
          'a__g1.5__c0',
          'a__g00__c0',
          'a__g0__c01',
          'a__g0__c0__',
          'a__g0c0',
          'a__g0__c0 ',
          ' a__g0__c0',
        ]),
        isEmpty,
      );
    });

    test('takes nothing that is too large to be a generation', () {
      expect(keysOf('a', ['a__g99999999999999999999__c0']), isEmpty);
    });

    test('a key made of a chunk record owns only the records beyond it', () {
      expect(keysOf('a__g0__c0', ['a__g0__c0__g0__c0', 'a__g0__c0']), [
        'a__g0__c0__g0__c0',
      ]);
      expect(keysOf('a', ['a__g0__c0__g0__c0']), isEmpty);
    });

    test('keys with underscores and slashes match only themselves', () {
      expect(
        keysOf('dir/a_b', [
          'dir/a_b__g1__c0',
          'dir/a__g1__c0',
          'dir/a_b_g1__c0',
        ]),
        ['dir/a_b__g1__c0'],
      );
    });

    test('a record can belong to no key but its own', () {
      // `x__g5__c7` has exactly one reading: key `x`, generation 5, index 7.
      // Any other key that owns it would need a different split of the same
      // string, and the tail `__g<digits>__c<digits>` splits only one way.
      const record = 'x__g5__c7';
      for (final key in ['x__g5', 'x__g', 'x_', 'x__', 'x__g5__c', '']) {
        expect(keysOf(key, [record]), isEmpty, reason: 'key "$key"');
      }
      expect(keysOf('x', [record]), [record]);
    });
  });
}
