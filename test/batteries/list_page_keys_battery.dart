import 'dart:math';

import 'package:cellar/src/contract/list_page.dart';
import 'package:test/test.dart';

/// A model of the 1.0.0 layout's records: record key -> whether the record is
/// a manifest (its object is the key before the suffix). A plain record's
/// object is its own key.
typedef _Records = Map<String, bool>;

const _suffix = '__manifest';
final _chunk = RegExp(r'^(.+)__g([0-9]+)__c([0-9]+)$');

/// The object a listing answers for a record, or null for a chunk-shaped
/// record, which is no object.
String? _objectOf(String record, bool manifest) {
  if (_chunk.hasMatch(record)) return null;
  return manifest
      ? record.substring(0, record.length - _suffix.length)
      : record;
}

/// What a probe answers for [key]: the manifest of [key], or a plain record
/// of [key] whose key is not chunk-shaped.
bool _probe(_Records records, String key) {
  if (records[key + _suffix] == true) return true;
  return records[key] == false && !_chunk.hasMatch(key);
}

/// One page as the store and the engine build it: the current keys after the
/// cursor, the old objects the scan meets in record order, and the probes of
/// the last scanned key's prefixes; [probes] false leaves the probes out.
({List<String> keys, String? cursor}) _page(
  _Records records,
  Set<String> current,
  String prefix,
  String? after,
  int limit, {
  required bool probes,
}) {
  final currentKeys =
      current
          .where(
            (key) =>
                key.startsWith(prefix) &&
                (after == null || key.compareTo(after) > 0),
          )
          .toList()
        ..sort();
  final scanned = <String>[];
  final start = after ?? prefix;
  final recordKeys = records.keys.where((r) => r.compareTo(start) >= 0).toList()
    ..sort();
  for (final record in recordKeys) {
    if (scanned.length == limit) break;
    final key = _objectOf(record, records[record]!);
    if (key == null || !key.startsWith(prefix)) continue;
    if (after != null && key.compareTo(after) <= 0) continue;
    scanned.add(key);
  }
  final probed = <String>[];
  if (probes && scanned.length == limit) {
    for (final candidate in probePrefixesOf(
      scanned.last,
      prefix: prefix,
      after: after,
    )) {
      if (_probe(records, candidate)) probed.add(candidate);
    }
  }
  return mergePageKeys(
    current: currentKeys,
    scanned: scanned,
    probed: probed,
    limit: limit,
  );
}

/// Walks the listing a page at a time. Between two pages each old object
/// moves to the current store with probability [moveRate]: the race the
/// listing must survive. A move changes the records, never the set of objects.
List<String> _walk(
  _Records records,
  Set<String> current,
  String prefix,
  int limit,
  Random rng,
  double moveRate, {
  required bool probes,
}) {
  final out = <String>[];
  String? after;
  for (var pages = 0; pages < 100000; pages++) {
    final page = _page(records, current, prefix, after, limit, probes: probes);
    out.addAll(page.keys);
    for (final record in records.keys.toList()) {
      final key = _objectOf(record, records[record]!);
      if (key != null && rng.nextDouble() < moveRate) {
        records.remove(record);
        current.add(key);
      }
    }
    if (page.cursor == null) return out;
    after = page.cursor;
  }
  fail('the walk did not end');
}

const _pieces = [
  'a',
  'b',
  'ab',
  'a-',
  'a.',
  'a_',
  'a0',
  '0',
  '-',
  '.',
  '_',
  'A',
  'z',
  'a__manifest',
  'a__g0__c1',
  'a__g0__c0',
  'a__m',
];

String _randomKey(Random rng, {required bool strict}) {
  final segments = <String>[];
  for (var i = 0; i < 1 + rng.nextInt(3); i++) {
    final piece = _pieces[rng.nextInt(_pieces.length)];
    segments.add(
      strict && !RegExp('[a-zA-Z0-9]').hasMatch(piece[0]) ? 'x$piece' : piece,
    );
  }
  return rng.nextInt(5) < 4 ? segments.join() : segments.join('/');
}

/// A store of random keys: each object is a manifest or a plain record, and a
/// fifth of the objects are already current.
(_Records, Set<String>) _randomStore(Random rng, {required bool strict}) {
  final records = <String, bool>{};
  final current = <String>{};
  final keys = <String>{
    for (var i = 0; i < rng.nextInt(13); i++) _randomKey(rng, strict: strict),
  };
  for (final key in keys) {
    if (rng.nextInt(5) == 0) {
      current.add(key);
      continue;
    }
    final manifest = rng.nextBool() && !key.endsWith(_suffix);
    final record = manifest ? key + _suffix : key;
    if (records.containsKey(record)) continue;
    records[record] = manifest;
  }
  return (records, current);
}

/// Every key a listing under [prefix] must return, sorted.
List<String> _truth(_Records records, Set<String> current, String prefix) {
  final all = <String>{...current};
  for (final entry in records.entries) {
    final key = _objectOf(entry.key, entry.value);
    if (key != null) all.add(key);
  }
  return all.where((key) => key.startsWith(prefix)).toList()..sort();
}

/// The empty prefix and every prefix of every key of the store.
Set<String> _prefixesOf(_Records records, Set<String> current) {
  final keys = <String>{...current};
  for (final entry in records.entries) {
    final key = _objectOf(entry.key, entry.value);
    if (key != null) keys.add(key);
  }
  final out = <String>{''};
  for (final key in keys) {
    for (var i = 1; i <= key.length; i++) {
      out.add(key.substring(0, i));
    }
  }
  return out;
}

/// The number of listings, over [trials] random stores, that differ from the
/// full sort.
int _mismatches({
  required int seed,
  required int trials,
  required bool strict,
  required bool probes,
}) {
  final rng = Random(seed);
  var mismatches = 0;
  for (var trial = 0; trial < trials; trial++) {
    final (records, current) = _randomStore(rng, strict: strict);
    for (final prefix in _prefixesOf(records, current)) {
      final truth = _truth(records, current, prefix);
      for (final limit in [1, 2, 3, 64]) {
        final got = _walk(
          Map.of(records),
          Set.of(current),
          prefix,
          limit,
          Random(trial * 97 + limit),
          0.5,
          probes: probes,
        );
        if (got.join('\u0000') != truth.join('\u0000')) mismatches++;
      }
    }
  }
  return mismatches;
}

/// The page keys of a listing over old objects in record order: the end of a
/// prefix, the probes, and the merge, against the full sort.
void runListPageKeysBattery() {
  group('prefixEnd', () {
    test('raises the last code unit, dropping trailing U+FFFF units', () {
      expect(prefixEnd('a'), 'b');
      expect(prefixEnd('ab'), 'ac');
      expect(prefixEnd('a/'), 'a0');
      expect(prefixEnd('a\uffff'), 'b');
      expect(prefixEnd('a\uffffb'), 'a\uffffc');
      expect(prefixEnd('a\uffff\uffff'), 'b');
    });

    test('has no end for an empty prefix or one made of U+FFFF', () {
      expect(prefixEnd(''), isNull);
      expect(prefixEnd('\uffff'), isNull);
      expect(prefixEnd('\uffff\uffff'), isNull);
    });

    test('is above every key that begins with the prefix', () {
      final rng = Random(7);
      const units = ['a', 'b', '-', '_', '\uffff', '\u{1F600}', '\u{FFFD}'];
      String randomUnits(int count) =>
          [for (var i = 0; i < count; i++) units[rng.nextInt(units.length)]]
              .join();
      for (var trial = 0; trial < 2000; trial++) {
        final prefix = randomUnits(rng.nextInt(3));
        final end = prefixEnd(prefix);
        for (var k = 0; k < 20; k++) {
          final key = prefix + randomUnits(rng.nextInt(3));
          if (end != null) {
            expect(key.compareTo(end), lessThan(0), reason: '"$key"');
          }
        }
      }
    });
  });

  group('probePrefixesOf', () {
    test('lists the proper prefixes after the cursor, shortest first', () {
      expect(probePrefixesOf('a-b', prefix: '', after: null), ['a', 'a-']);
      expect(probePrefixesOf('a-b', prefix: '', after: 'a'), ['a-']);
      expect(probePrefixesOf('a-b', prefix: 'a-', after: null), ['a-']);
      expect(probePrefixesOf('a', prefix: '', after: null), isEmpty);
    });
  });

  group('mergePageKeys', () {
    test('cuts the union at the limit and cursors at the last key', () {
      final page = mergePageKeys(
        current: ['c'],
        scanned: ['b', 'd'],
        probed: ['a'],
        limit: 3,
      );
      expect(page.keys, ['a', 'b', 'c']);
      expect(page.cursor, 'c');
    });

    test('a page that is not full has no cursor', () {
      final page = mergePageKeys(
        current: ['a'],
        scanned: ['a', 'b'],
        probed: const [],
        limit: 5,
      );
      expect(page.keys, ['a', 'b']);
      expect(page.cursor, isNull);
    });
  });

  group('a listing whose old objects come in record order', () {
    test('returns every key once, in key order, with the probes, grammar '
        'keys, with moves between pages', () {
      expect(_mismatches(seed: 1, trials: 300, strict: true, probes: true), 0);
    });

    test('returns every key once, in key order, with the probes, raw keys, '
        'with moves between pages', () {
      expect(_mismatches(seed: 2, trials: 300, strict: false, probes: true), 0);
    });

    test('fails without the probes, so the test can fail', () {
      expect(
        _mismatches(seed: 1, trials: 300, strict: true, probes: false),
        greaterThan(0),
      );
    });
  });
}
