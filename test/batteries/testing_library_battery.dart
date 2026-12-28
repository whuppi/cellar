import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/backend.dart' show StorageBackend, WriteOptions;
import 'package:cellar/cellar.dart';
import 'package:cellar/src/foundation/event_loop/event_loop.dart';
import 'package:cellar/src/testing/kit/conformance_bucket.dart';
import 'package:cellar/src/testing/kit/contract_check.dart';
import 'package:cellar/src/testing/kit/expect.dart' as kit;
import 'package:cellar/src/testing/kit/suite.dart';
import 'package:cellar/src/testing/storage_backend/fixture_bytes.dart'
    show sized;
import 'package:cellar/testing.dart';
import 'package:crypto/crypto.dart' as crypto;
import 'package:test/test.dart';

import '../harness/bytes_by.dart';
import '../harness/in_memory_backend.dart';
import '../harness/part_stacks.dart';
import '../harness/sha256.dart';
import '../harness/step_log.dart';
import '../harness/test_encryption.dart';
import '../harness/timeouts.dart';

/// The library behind `package:cellar/testing.dart`: its matchers agree with
/// `package:test`'s, its collector runs a check as a test framework would, and
/// its suites report what a backend does.
void runTestingLibraryBattery() {
  group('the testing library', () {
    _agreement();
    _collector();
    _reports();
    _kitRules();

    test('the bytes of a sized fixture count up and wrap at 256', () {
      for (final n in [0, 1, 255, 256, 257, 300 * 1024]) {
        expect(
          sized(n),
          Uint8List.fromList(List<int>.generate(n, (i) => i & 0xFF)),
          reason: '$n bytes',
        );
      }
    });

    test('the SHA-256 of the test harness is that of package:crypto, at every '
        'length around a block', () {
      for (final n in [
        for (var length = 0; length <= 130; length++) length,
        4096,
        100 * 1024 + 7,
      ]) {
        final message = bytesBy(n, (i) => (i * 7 + 3) % 251);
        final digest = '${crypto.sha256.convert(message)}';
        expect(sha256Hex(message), digest, reason: '$n bytes');
        expect(
          sha256Hex(message.toList()),
          digest,
          reason: '$n bytes in a plain list',
        );
      }
    });
  });
}

// ── The kit agrees with package:test ────────────────────────────────────────

/// One (value, matcher) pair, with the verdict both must give.
typedef _Row = ({
  String label,
  Object? actual,
  Object? kitMatcher,
  Object? testMatcher,
  bool matches,
});

_Row _row(
  String label,
  Object? actual,
  Object? kitMatcher,
  Object? testMatcher, {
  required bool matches,
}) => (
  label: label,
  actual: actual,
  kitMatcher: kitMatcher,
  testMatcher: testMatcher,
  matches: matches,
);

Matcher _wrapped(Object? matcher) =>
    matcher is Matcher ? matcher : equals(matcher);

final _sameList = [1];

class _Reading {
  _Reading(this.name, this.size);
  final String name;
  final int size;
}

final List<_Row> _rows = [
  // equals: values
  _row('equals a string', 'a', 'a', 'a', matches: true),
  _row(
    'equals a different string',
    'b',
    kit.equals('a'),
    equals('a'),
    matches: false,
  ),
  _row(
    'equals a string against a number',
    1,
    kit.equals('a'),
    equals('a'),
    matches: false,
  ),
  _row('equals a number', 1, kit.equals(1), equals(1), matches: true),
  _row('equals another number', 2, kit.equals(1), equals(1), matches: false),
  _row('equals null', null, kit.equals(null), equals(null), matches: true),
  _row(
    'equals null against zero',
    0,
    kit.equals(null),
    equals(null),
    matches: false,
  ),
  _row(
    'equals NaN',
    double.nan,
    kit.equals(double.nan),
    equals(double.nan),
    matches: true,
  ),
  // equals: lists
  _row(
    'equal lists',
    [1, 2, 3],
    kit.equals([1, 2, 3]),
    equals([1, 2, 3]),
    matches: true,
  ),
  _row(
    'a shorter list',
    [1, 2],
    kit.equals([1, 2, 3]),
    equals([1, 2, 3]),
    matches: false,
  ),
  _row(
    'a longer list',
    [1, 2, 3, 4],
    kit.equals([1, 2, 3]),
    equals([1, 2, 3]),
    matches: false,
  ),
  _row(
    'a list with another element',
    [1, 2, 4],
    kit.equals([1, 2, 3]),
    equals([1, 2, 3]),
    matches: false,
  ),
  _row(
    'empty lists',
    <int>[],
    kit.equals(<int>[]),
    equals(<int>[]),
    matches: true,
  ),
  _row(
    'nested lists',
    [
      [1],
      [2, 3],
    ],
    kit.equals([
      [1],
      [2, 3],
    ]),
    equals([
      [1],
      [2, 3],
    ]),
    matches: true,
  ),
  _row(
    'nested lists that differ',
    [
      [1],
      [2, 4],
    ],
    kit.equals([
      [1],
      [2, 3],
    ]),
    equals([
      [1],
      [2, 3],
    ]),
    matches: false,
  ),
  _row(
    'a list against a number',
    5,
    kit.equals([1]),
    equals([1]),
    matches: false,
  ),
  _row(
    'bytes against a list',
    Uint8List.fromList([1, 2]),
    kit.equals([1, 2]),
    equals([1, 2]),
    matches: true,
  ),
  _row(
    'bytes against bytes',
    Uint8List.fromList([1, 2]),
    kit.equals(Uint8List.fromList([1, 2])),
    equals(Uint8List.fromList([1, 2])),
    matches: true,
  ),
  _row(
    'bytes that differ',
    Uint8List.fromList([1, 3]),
    kit.equals(Uint8List.fromList([1, 2])),
    equals(Uint8List.fromList([1, 2])),
    matches: false,
  ),
  _row(
    'no bytes against an empty list',
    Uint8List(0),
    kit.equals(<int>[]),
    equals(<int>[]),
    matches: true,
  ),
  // equals: maps
  _row(
    'equal maps',
    {'a': 1},
    kit.equals({'a': 1}),
    equals({'a': 1}),
    matches: true,
  ),
  _row(
    'a map with another value',
    {'a': 2},
    kit.equals({'a': 1}),
    equals({'a': 1}),
    matches: false,
  ),
  _row(
    'a map with an extra key',
    {'a': 1, 'b': 2},
    kit.equals({'a': 1}),
    equals({'a': 1}),
    matches: false,
  ),
  _row(
    'a map with a missing key',
    {'b': 1},
    kit.equals({'a': 1}),
    equals({'a': 1}),
    matches: false,
  ),
  _row(
    'nested maps',
    {
      'a': [
        1,
        {'b': 2},
      ],
    },
    kit.equals({
      'a': [
        1,
        {'b': 2},
      ],
    }),
    equals({
      'a': [
        1,
        {'b': 2},
      ],
    }),
    matches: true,
  ),
  _row(
    'nested maps that differ',
    {
      'a': [
        1,
        {'b': 3},
      ],
    },
    kit.equals({
      'a': [
        1,
        {'b': 2},
      ],
    }),
    equals({
      'a': [
        1,
        {'b': 2},
      ],
    }),
    matches: false,
  ),
  _row(
    'a map against a list',
    [1],
    kit.equals({'a': 1}),
    equals({'a': 1}),
    matches: false,
  ),
  // equals: sets
  _row(
    'equal sets in another order',
    {2, 1},
    kit.equals({1, 2}),
    equals({1, 2}),
    matches: true,
  ),
  _row(
    'sets that differ',
    {1, 3},
    kit.equals({1, 2}),
    equals({1, 2}),
    matches: false,
  ),
  _row(
    'a larger set',
    {1, 2, 3},
    kit.equals({1, 2}),
    equals({1, 2}),
    matches: false,
  ),
  _row(
    'a smaller set',
    {1},
    kit.equals({1, 2}),
    equals({1, 2}),
    matches: false,
  ),
  _row(
    'a set against a list',
    [2, 1],
    kit.equals({1, 2}),
    equals({1, 2}),
    matches: true,
  ),
  _row(
    'a set against a number',
    1,
    kit.equals({1}),
    equals({1}),
    matches: false,
  ),
  // equals: matchers among the elements
  _row(
    'a matcher among list elements',
    [1, 5],
    kit.equals([1, kit.greaterThanOrEqualTo(2)]),
    equals([1, greaterThanOrEqualTo(2)]),
    matches: true,
  ),
  _row(
    'a matcher that fails among list elements',
    [1, 1],
    kit.equals([1, kit.greaterThanOrEqualTo(2)]),
    equals([1, greaterThanOrEqualTo(2)]),
    matches: false,
  ),
  _row(
    'a matcher among map values',
    {'k': 3},
    kit.equals({'k': kit.isA<int>()}),
    equals({'k': isA<int>()}),
    matches: true,
  ),
  // null and booleans
  _row('isNull of null', null, kit.isNull, isNull, matches: true),
  _row('isNull of zero', 0, kit.isNull, isNull, matches: false),
  _row('isNotNull of zero', 0, kit.isNotNull, isNotNull, matches: true),
  _row('isNotNull of null', null, kit.isNotNull, isNotNull, matches: false),
  _row('isTrue of true', true, kit.isTrue, isTrue, matches: true),
  _row('isTrue of false', false, kit.isTrue, isTrue, matches: false),
  _row('isTrue of a number', 1, kit.isTrue, isTrue, matches: false),
  _row('isFalse of false', false, kit.isFalse, isFalse, matches: true),
  _row('isFalse of null', null, kit.isFalse, isFalse, matches: false),
  // identity
  _row(
    'same of the one instance',
    _sameList,
    kit.same(_sameList),
    same(_sameList),
    matches: true,
  ),
  _row(
    'same of an equal instance',
    [1],
    kit.same(_sameList),
    same(_sameList),
    matches: false,
  ),
  // length and emptiness
  _row(
    'hasLength of a list',
    [1, 2, 3],
    kit.hasLength(3),
    hasLength(3),
    matches: true,
  ),
  _row(
    'hasLength of the wrong size',
    [1, 2],
    kit.hasLength(3),
    hasLength(3),
    matches: false,
  ),
  _row(
    'hasLength of a string',
    'abc',
    kit.hasLength(3),
    hasLength(3),
    matches: true,
  ),
  _row(
    'hasLength of a map',
    {'a': 1},
    kit.hasLength(1),
    hasLength(1),
    matches: true,
  ),
  _row(
    'hasLength with a matcher',
    [1, 2],
    kit.hasLength(kit.lessThan(5)),
    hasLength(lessThan(5)),
    matches: true,
  ),
  _row(
    'hasLength of a number',
    5,
    kit.hasLength(1),
    hasLength(1),
    matches: false,
  ),
  _row(
    'hasLength of null',
    null,
    kit.hasLength(0),
    hasLength(0),
    matches: false,
  ),
  _row('isEmpty of an empty string', '', kit.isEmpty, isEmpty, matches: true),
  _row('isEmpty of a string', 'a', kit.isEmpty, isEmpty, matches: false),
  _row(
    'isEmpty of an empty list',
    <int>[],
    kit.isEmpty,
    isEmpty,
    matches: true,
  ),
  _row('isEmpty of a list', [1], kit.isEmpty, isEmpty, matches: false),
  _row(
    'isEmpty of an empty map',
    <int, int>{},
    kit.isEmpty,
    isEmpty,
    matches: true,
  ),
  _row('isEmpty of a map', {1: 2}, kit.isEmpty, isEmpty, matches: false),
  _row(
    'isEmpty of no bytes',
    Uint8List(0),
    kit.isEmpty,
    isEmpty,
    matches: true,
  ),
  _row('isNotEmpty of a list', [1], kit.isNotEmpty, isNotEmpty, matches: true),
  _row(
    'isNotEmpty of an empty list',
    <int>[],
    kit.isNotEmpty,
    isNotEmpty,
    matches: false,
  ),
  _row(
    'isNotEmpty of a string',
    'a',
    kit.isNotEmpty,
    isNotEmpty,
    matches: true,
  ),
  // types and features
  _row('isA of an int', 1, kit.isA<int>(), isA<int>(), matches: true),
  _row('isA of a string', 'a', kit.isA<int>(), isA<int>(), matches: false),
  _row('isA of null', null, kit.isA<Object>(), isA<Object>(), matches: false),
  _row(
    'isA of bytes as a list',
    Uint8List(1),
    kit.isA<List<int>>(),
    isA<List<int>>(),
    matches: true,
  ),
  _row(
    'having a feature that matches',
    StateError('x'),
    kit.isA<StateError>().having((e) => e.message, 'message', 'x'),
    isA<StateError>().having((e) => e.message, 'message', 'x'),
    matches: true,
  ),
  _row(
    'having a feature that differs',
    StateError('y'),
    kit.isA<StateError>().having((e) => e.message, 'message', 'x'),
    isA<StateError>().having((e) => e.message, 'message', 'x'),
    matches: false,
  ),
  _row(
    'having on another type',
    ArgumentError('x'),
    kit.isA<StateError>().having((e) => e.message, 'message', 'x'),
    isA<StateError>().having((e) => e.message, 'message', 'x'),
    matches: false,
  ),
  _row(
    'having twice, both holding',
    _Reading('a', 3),
    kit
        .isA<_Reading>()
        .having((r) => r.name, 'name', 'a')
        .having((r) => r.size, 'size', kit.lessThan(5)),
    isA<_Reading>()
        .having((r) => r.name, 'name', 'a')
        .having((r) => r.size, 'size', lessThan(5)),
    matches: true,
  ),
  _row(
    'having twice, the second failing',
    _Reading('a', 9),
    kit
        .isA<_Reading>()
        .having((r) => r.name, 'name', 'a')
        .having((r) => r.size, 'size', kit.lessThan(5)),
    isA<_Reading>()
        .having((r) => r.name, 'name', 'a')
        .having((r) => r.size, 'size', lessThan(5)),
    matches: false,
  ),
  _row(
    'having with a matcher over a collection',
    _Reading('abc', 1),
    kit.isA<_Reading>().having((r) => r.name, 'name', kit.contains('b')),
    isA<_Reading>().having((r) => r.name, 'name', contains('b')),
    matches: true,
  ),
  // combinators
  _row(
    'anyOf values, one equal',
    2,
    kit.anyOf([1, 2, 3]),
    anyOf([1, 2, 3]),
    matches: true,
  ),
  _row(
    'anyOf values, none equal',
    4,
    kit.anyOf([1, 2, 3]),
    anyOf([1, 2, 3]),
    matches: false,
  ),
  _row(
    'anyOf matchers, the first',
    null,
    kit.anyOf([kit.isNull, kit.equals('x')]),
    anyOf([isNull, equals('x')]),
    matches: true,
  ),
  _row(
    'anyOf matchers, the second',
    'x',
    kit.anyOf([kit.isNull, kit.equals('x')]),
    anyOf([isNull, equals('x')]),
    matches: true,
  ),
  _row(
    'anyOf matchers, none',
    'y',
    kit.anyOf([kit.isNull, kit.equals('x')]),
    anyOf([isNull, equals('x')]),
    matches: false,
  ),
  _row(
    'anyOf a matcher and a value',
    'a',
    kit.anyOf([kit.isA<int>(), 'a']),
    anyOf([isA<int>(), 'a']),
    matches: true,
  ),
  _row(
    'isNot of a value it differs from',
    2,
    kit.isNot(1),
    isNot(1),
    matches: true,
  ),
  _row('isNot of a value it equals', 1, kit.isNot(1), isNot(1), matches: false),
  _row(
    'isNot of a matcher that holds',
    null,
    kit.isNot(kit.isNull),
    isNot(isNull),
    matches: false,
  ),
  _row(
    'isNot of a matcher that fails',
    1,
    kit.isNot(kit.isNull),
    isNot(isNull),
    matches: true,
  ),
  _row('anything of null', null, kit.anything, anything, matches: true),
  _row('anything of a number', 0, kit.anything, anything, matches: true),
  // strings, containers
  _row(
    'endsWith a suffix',
    'abc',
    kit.endsWith('bc'),
    endsWith('bc'),
    matches: true,
  ),
  _row(
    'endsWith a prefix',
    'abc',
    kit.endsWith('a'),
    endsWith('a'),
    matches: false,
  ),
  _row(
    'endsWith of a number',
    5,
    kit.endsWith('5'),
    endsWith('5'),
    matches: false,
  ),
  _row(
    'contains in a string',
    'abc',
    kit.contains('b'),
    contains('b'),
    matches: true,
  ),
  _row(
    'contains absent from a string',
    'abc',
    kit.contains('z'),
    contains('z'),
    matches: false,
  ),
  _row(
    'contains in a list',
    [1, 2],
    kit.contains(2),
    contains(2),
    matches: true,
  ),
  _row(
    'contains absent from a list',
    [1, 2],
    kit.contains(3),
    contains(3),
    matches: false,
  ),
  _row(
    'contains a matcher in a list',
    ['a', 1],
    kit.contains(kit.isA<int>()),
    contains(isA<int>()),
    matches: true,
  ),
  _row(
    'contains a key in a map',
    {'k': 1},
    kit.contains('k'),
    contains('k'),
    matches: true,
  ),
  _row(
    'contains an absent key in a map',
    {'k': 1},
    kit.contains('x'),
    contains('x'),
    matches: false,
  ),
  _row('contains in a number', 5, kit.contains(5), contains(5), matches: false),
  _row('contains in null', null, kit.contains(5), contains(5), matches: false),
  _row(
    'containsAll, in another order',
    [1, 2, 3],
    kit.containsAll([3, 1]),
    containsAll([3, 1]),
    matches: true,
  ),
  _row(
    'containsAll with one absent',
    [1, 2],
    kit.containsAll([3]),
    containsAll([3]),
    matches: false,
  ),
  _row(
    'containsAll of nothing',
    [1],
    kit.containsAll(<int>[]),
    containsAll(<int>[]),
    matches: true,
  ),
  _row(
    'containsAll with matchers',
    ['a', 1],
    kit.containsAll([kit.isA<int>(), 'a']),
    containsAll([isA<int>(), 'a']),
    matches: true,
  ),
  _row(
    'containsAll with matchers that need two elements',
    ['a', 'b'],
    kit.containsAll([kit.isA<String>(), 'a']),
    containsAll([isA<String>(), 'a']),
    matches: true,
  ),
  _row(
    'containsAll with a value twice',
    [1],
    kit.containsAll([1, 1]),
    containsAll([1, 1]),
    matches: false,
  ),
  _row(
    'unorderedEquals, reversed',
    [1, 2, 3],
    kit.unorderedEquals([3, 2, 1]),
    unorderedEquals([3, 2, 1]),
    matches: true,
  ),
  _row(
    'unorderedEquals with an extra element',
    [1, 2, 3],
    kit.unorderedEquals([1, 2]),
    unorderedEquals([1, 2]),
    matches: false,
  ),
  _row(
    'unorderedEquals with a missing element',
    [1, 2],
    kit.unorderedEquals([1, 2, 3]),
    unorderedEquals([1, 2, 3]),
    matches: false,
  ),
  _row(
    'unorderedEquals with other counts',
    [1, 1, 2],
    kit.unorderedEquals([1, 2, 2]),
    unorderedEquals([1, 2, 2]),
    matches: false,
  ),
  _row(
    'unorderedEquals of nothing',
    <int>[],
    kit.unorderedEquals(<int>[]),
    unorderedEquals(<int>[]),
    matches: true,
  ),
  _row(
    'unorderedEquals with matchers',
    ['a', 1],
    kit.unorderedEquals([kit.isA<int>(), 'a']),
    unorderedEquals([isA<int>(), 'a']),
    matches: true,
  ),
  _row(
    'unorderedEquals of a set',
    {2, 1},
    kit.unorderedEquals([1, 2]),
    unorderedEquals([1, 2]),
    matches: true,
  ),
  _row(
    'unorderedEquals of a number',
    1,
    kit.unorderedEquals([1]),
    unorderedEquals([1]),
    matches: false,
  ),
  // order
  _row('lessThan below', 4, kit.lessThan(5), lessThan(5), matches: true),
  _row('lessThan at', 5, kit.lessThan(5), lessThan(5), matches: false),
  _row('lessThan above', 6, kit.lessThan(5), lessThan(5), matches: false),
  _row('lessThan a fraction', 4.5, kit.lessThan(5), lessThan(5), matches: true),
  _row(
    'lessThanOrEqualTo at',
    5,
    kit.lessThanOrEqualTo(5),
    lessThanOrEqualTo(5),
    matches: true,
  ),
  _row(
    'lessThanOrEqualTo above',
    6,
    kit.lessThanOrEqualTo(5),
    lessThanOrEqualTo(5),
    matches: false,
  ),
  _row(
    'greaterThanOrEqualTo at',
    5,
    kit.greaterThanOrEqualTo(5),
    greaterThanOrEqualTo(5),
    matches: true,
  ),
  _row(
    'greaterThanOrEqualTo below',
    4,
    kit.greaterThanOrEqualTo(5),
    greaterThanOrEqualTo(5),
    matches: false,
  ),
];

/// A closure, future or value for the two sides of an asynchronous pair; each
/// side takes a fresh one.
typedef _AsyncRow = ({
  String label,
  Object? Function() actual,
  Object? kitMatcher,
  Object testMatcher,
  bool matches,
});

_AsyncRow _asyncRow(
  String label,
  Object? Function() actual,
  Object? kitMatcher,
  Object testMatcher, {
  required bool matches,
}) => (
  label: label,
  actual: actual,
  kitMatcher: kitMatcher,
  testMatcher: testMatcher,
  matches: matches,
);

Never _throwState() => throw StateError('x');

final List<_AsyncRow> _asyncRows = [
  _asyncRow(
    'a closure that throws, any error',
    () => _throwState,
    kit.throwsA(kit.anything),
    throwsA(anything),
    matches: true,
  ),
  _asyncRow(
    'a closure that throws the error asked for',
    () => _throwState,
    kit.throwsA(kit.isA<StateError>()),
    throwsA(isA<StateError>()),
    matches: true,
  ),
  _asyncRow(
    'a closure that throws another error',
    () => _throwState,
    kit.throwsA(kit.isA<ArgumentError>()),
    throwsA(isA<ArgumentError>()),
    matches: false,
  ),
  _asyncRow(
    'a closure that returns',
    () =>
        () => 1,
    kit.throwsA(kit.anything),
    throwsA(anything),
    matches: false,
  ),
  _asyncRow(
    'a closure that returns a future that fails',
    () =>
        () => Future<void>.error(StateError('x')),
    kit.throwsA(kit.isA<StateError>()),
    throwsA(isA<StateError>()),
    matches: true,
  ),
  _asyncRow(
    'a closure that returns a future that completes',
    () =>
        () => Future<int>.value(1),
    kit.throwsA(kit.anything),
    throwsA(anything),
    matches: false,
  ),
  _asyncRow(
    'a future that fails',
    () => Future<void>.error(StateError('x')),
    kit.throwsA(kit.isA<StateError>()),
    throwsA(isA<StateError>()),
    matches: true,
  ),
  _asyncRow(
    'a future that fails late',
    () async {
      await eventLoopTurn();
      _throwState();
    },
    kit.throwsA(kit.isA<StateError>()),
    throwsA(isA<StateError>()),
    matches: true,
  ),
  _asyncRow(
    'a future that fails with another error',
    () => Future<void>.error(StateError('x')),
    kit.throwsA(kit.isA<ArgumentError>()),
    throwsA(isA<ArgumentError>()),
    matches: false,
  ),
  _asyncRow(
    'a future that completes',
    () => Future<int>.value(1),
    kit.throwsA(kit.anything),
    throwsA(anything),
    matches: false,
  ),
  _asyncRow(
    'a future whose error has a feature',
    () => Future<void>.error(FormatException('f')),
    kit.throwsA(
      kit.isA<FormatException>().having((e) => e.message, 'message', 'f'),
    ),
    throwsA(isA<FormatException>().having((e) => e.message, 'message', 'f')),
    matches: true,
  ),
  _asyncRow(
    'a future whose error has another feature',
    () => Future<void>.error(FormatException('g')),
    kit.throwsA(
      kit.isA<FormatException>().having((e) => e.message, 'message', 'f'),
    ),
    throwsA(isA<FormatException>().having((e) => e.message, 'message', 'f')),
    matches: false,
  ),
  _asyncRow(
    'a number',
    () => 5,
    kit.throwsA(kit.anything),
    throwsA(anything),
    matches: false,
  ),
  _asyncRow(
    'null',
    () => null,
    kit.throwsA(kit.anything),
    throwsA(anything),
    matches: false,
  ),
  _asyncRow(
    'throwsStateError over the error',
    () => _throwState,
    kit.throwsStateError,
    throwsStateError,
    matches: true,
  ),
  _asyncRow(
    'throwsStateError over another error',
    () =>
        () => throw ArgumentError('x'),
    kit.throwsStateError,
    throwsStateError,
    matches: false,
  ),
  _asyncRow(
    'throwsArgumentError over the error',
    () =>
        () => throw ArgumentError('x'),
    kit.throwsArgumentError,
    throwsArgumentError,
    matches: true,
  ),
  _asyncRow(
    'throwsArgumentError over a future that completes',
    () => Future<void>.value(),
    kit.throwsArgumentError,
    throwsArgumentError,
    matches: false,
  ),
  _asyncRow(
    'completes over a value',
    () => Future<int>.value(1),
    kit.completes,
    completes,
    matches: true,
  ),
  _asyncRow(
    'completes over a late value',
    () async {
      await eventLoopTurn();
      return 1;
    },
    kit.completes,
    completes,
    matches: true,
  ),
  _asyncRow(
    'completes over a number',
    () => 5,
    kit.completes,
    completes,
    matches: false,
  ),
  _asyncRow(
    'completes over a failure',
    () => Future<int>.error(StateError('x')),
    kit.completes,
    completes,
    matches: false,
  ),
];

void _agreement() {
  group('agrees with package:test', () {
    test('the table has sixty pairs or more', () {
      expect(_rows.length + _asyncRows.length, greaterThanOrEqualTo(60));
      expect(_rows.where((row) => row.matches), isNotEmpty);
      expect(_rows.where((row) => !row.matches), isNotEmpty);
    });

    for (final row in _rows) {
      test(row.label, () {
        final testVerdict = _wrapped(row.testMatcher).matches(row.actual, {});
        final kitVerdict = kit.wrap(row.kitMatcher).check(row.actual) == null;
        expect(testVerdict, row.matches, reason: 'package:test');
        expect(kitVerdict, testVerdict, reason: 'the kit');
        if (row.matches) {
          kit.expect(row.actual, row.kitMatcher);
        } else {
          expect(
            () => kit.expect(row.actual, row.kitMatcher),
            throwsA(isA<ConformanceFailure>()),
          );
        }
      });
    }

    for (final row in _asyncRows) {
      test(row.label, () async {
        final String? found;
        try {
          // package:test does not export its AsyncMatcher type.
          found = await (row.testMatcher as dynamic).matchAsync(
            row.actual(),
          ) as String?;
        } on Object {
          expect(row.matches, isFalse, reason: 'package:test');
          await _expectKitFails(row);
          return;
        }
        expect(found == null, row.matches, reason: 'package:test');
        if (row.matches) {
          await kit.expectLater(row.actual(), row.kitMatcher);
        } else {
          await _expectKitFails(row);
        }
      });
    }

    test('expect refuses an asynchronous matcher', () {
      expect(
        () => kit.expect(Future<void>.value(), kit.completes),
        throwsStateError,
      );
    });

    test('a failure says what was expected and what was found', () {
      expect(
        () => kit.expect([1, 2], kit.equals([1, 3]), reason: 'because'),
        throwsA(
          isA<ConformanceFailure>().having(
            (e) => e.message,
            'message',
            allOf(
              contains('Expected: [1, 3]'),
              contains('Actual: [1, 2]'),
              contains('at location [1]'),
              contains('because'),
            ),
          ),
        ),
      );
    });
  });
}

Future<void> _expectKitFails(_AsyncRow row) async {
  Object? thrown;
  try {
    await kit.expectLater(row.actual(), row.kitMatcher);
  } on Object catch (error) {
    thrown = error;
  }
  expect(
    thrown,
    isNotNull,
    reason: 'the kit must fail where package:test does',
  );
}

// ── The collector ───────────────────────────────────────────────────────────

void _collector() {
  group('the collector', () {
    test('runs set-ups in, the body, cleanups back, tear-downs out', () async {
      final log = <String>[];
      final s = Suite();
      s.group('outer', () {
        s.setUp(() => log.add('setUp outer'));
        s.tearDown(() => log.add('tearDown outer'));
        s.group('inner', () {
          s.setUp(() async => log.add('setUp inner'));
          s.tearDown(() async => log.add('tearDown inner'));
          s.check('body', () {
            log.add('body');
            s.addCleanup(() => log.add('cleanup 1'));
            s.addCleanup(() async => log.add('cleanup 2'));
          });
        });
      });

      expect(s.checks.single.name, 'outer inner body');
      expect(await s.checks.single.run(), CheckOutcome.passed);
      expect(log, [
        'setUp outer',
        'setUp inner',
        'body',
        'cleanup 2',
        'cleanup 1',
        'tearDown inner',
        'tearDown outer',
      ]);
    });

    test('runs a fresh run of the set-ups for each check', () async {
      var built = 0;
      final s = Suite();
      s.setUp(() => built++);
      s.check('a', () {});
      s.check('b', () {});

      for (final check in s.checks) {
        await check.run();
      }

      expect(built, 2);
    });

    test('a cleanup and a tear-down run when the body throws, and the '
        'body\'s failure wins', () async {
      final log = <String>[];
      final s = Suite();
      s.group('g', () {
        s.tearDown(() {
          log.add('tearDown');
          throw StateError('tear-down');
        });
        s.check('c', () {
          s.addCleanup(() {
            log.add('cleanup');
            throw StateError('cleanup');
          });
          throw ArgumentError('body');
        });
      });

      await expectLater(
        s.checks.single.run(),
        throwsA(
          isA<ArgumentError>().having((e) => e.message, 'message', 'body'),
        ),
      );
      expect(log, ['cleanup', 'tearDown']);
    });

    test('a failing tear-down fails a body that passed', () async {
      final s = Suite();
      s.tearDown(() => throw StateError('tear-down'));
      s.check('c', () {});

      await expectLater(s.checks.single.run(), throwsStateError);
    });

    test('a failed expectation is a ConformanceFailure', () async {
      final s = Suite();
      s.check('c', () => s.expect(1, 2));

      await expectLater(
        s.checks.single.run(),
        throwsA(isA<ConformanceFailure>()),
      );
    });

    test('notApplicable ends the check with that outcome, and still tears '
        'down', () async {
      final log = <String>[];
      final s = Suite();
      s.tearDown(() => log.add('tearDown'));
      s.check('c', () {
        s.addCleanup(() => log.add('cleanup'));
        s.notApplicable('no mover');
      });

      final check = s.checks.single;
      expect(await check.run(), CheckOutcome.notApplicable);
      expect(await check.runWithReason(), (
        CheckOutcome.notApplicable,
        'no mover',
      ));
      expect(log, ['cleanup', 'tearDown', 'cleanup', 'tearDown']);
    });

    test('notApplicable from a set-up skips the later set-ups and the '
        'tear-downs of groups it never reached', () async {
      final log = <String>[];
      final s = Suite();
      s.setUp(() => log.add('setUp outer'));
      s.tearDown(() => log.add('tearDown outer'));
      s.group('inner', () {
        s.setUp(() => s.notApplicable('not here'));
        s.group('deeper', () {
          s.setUp(() => log.add('setUp deeper'));
          s.tearDown(() => log.add('tearDown deeper'));
          s.check('c', () => log.add('body'));
        });
      });

      expect(await s.checks.single.run(), CheckOutcome.notApplicable);
      expect(log, ['setUp outer', 'tearDown outer']);
    });

    test('an expectation on a future that fails after the body returned '
        'fails the check', () async {
      final s = Suite();
      s.check('late', () {
        s.expect(() async {
          await eventLoopTurn();
          throw StateError('late');
        }(), kit.throwsA(kit.isA<ArgumentError>()));
      });

      await expectLater(
        s.checks.single.run(),
        throwsA(isA<ConformanceFailure>()),
      );
    });

    test('an expectation on a future that completes after the body returned '
        'is waited for and passes', () async {
      var settled = false;
      final s = Suite();
      s.check('late', () {
        s.expect(() async {
          await eventLoopTurn();
          settled = true;
          throw StateError('late');
        }(), kit.throwsStateError);
      });

      expect(await s.checks.single.run(), CheckOutcome.passed);
      expect(settled, isTrue);
    });

    test('an expectation that a closure throws is held at once', () async {
      final s = Suite();
      s.check('c', () => s.expect(() => 1, kit.throwsA(kit.anything)));

      await expectLater(
        s.checks.single.run(),
        throwsA(isA<ConformanceFailure>()),
      );
    });

    test('a future expected to fail but held by a later failure is not left '
        'unhandled', () async {
      final s = Suite();
      s.check('c', () {
        s.expect(Future<void>.error(StateError('x')), kit.completes);
        throw ArgumentError('body');
      });

      await expectLater(s.checks.single.run(), throwsArgumentError);
    });

    test('a name joins its groups with one space, an unnamed root adds '
        'nothing', () {
      final s = Suite();
      s.check('top', () {});
      s.group('a', () => s.group('b', () => s.check('c', () {})));

      expect(s.checks.map((check) => check.name), ['top', 'a b c']);
    });

    test(
      'a check carries the suite bound and the tag it was declared under',
      () {
        final s = Suite(bound: const Duration(seconds: 6));
        s.check('plain', () {});
        s.tagged('t', () => s.check('slow', () {}));

        expect(s.checks[0].timeout, const Duration(seconds: 6));
        expect(tagOf(s.checks[0]), isNull);
        expect(s.checks[1].timeout, const Duration(seconds: 6));
        expect(tagOf(s.checks[1]), 't');
        expect(s.checks[1].name, 'slow');
      },
    );

    test('two checks of one suite run at the same time, each in a world of '
        'its own', () async {
      var worlds = 0;
      final log = <String>[];
      final checks = collectChecks((s) {
        late String mine;
        s.setUp(() => mine = 'world ${++worlds}');
        for (final name in ['a', 'b']) {
          s.check(name, () async {
            s.addCleanup(() => log.add('$name cleans $mine'));
            await eventLoopTurn();
            log.add('$name sees $mine');
          });
        }
      });

      final outcomes = await Future.wait(checks.map((check) => check.run()));

      expect(outcomes, [CheckOutcome.passed, CheckOutcome.passed]);
      expect(
        log,
        unorderedEquals([
          'a sees world 1',
          'b sees world 2',
          'a cleans world 1',
          'b cleans world 2',
        ]),
      );
    });

    test('a check runs again in a new world', () async {
      var worlds = 0;
      final seen = <String>[];
      final check = collectChecks((s) {
        late String mine;
        s.setUp(() => mine = 'world ${++worlds}');
        s.check('c', () => seen.add(mine));
      }).single;

      await check.run();
      await check.run();

      expect(seen, ['world 1', 'world 2']);
    });

    test('a battery function that registers other names the second time '
        'fails the run, naming the change', () async {
      var calls = 0;
      final check = collectChecks((s) {
        s.check(calls++ == 0 ? 'first name' : 'other name', () {});
      }).single;

      await expectLater(
        check.run(),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            allOf(
              contains('changed between two collections'),
              contains('"first name"'),
            ),
          ),
        ),
      );
    });
  });
}

// ── The reports ─────────────────────────────────────────────────────────────

/// A backend that breaks one promise: a read returns the bytes with the first
/// one changed.
class _CorruptingBackend extends InMemoryBackend {
  @override
  Future<Uint8List> read(String key) async {
    final bytes = Uint8List.fromList(await super.read(key));
    if (bytes.isNotEmpty) bytes[0] ^= 1;
    return bytes;
  }
}

/// A backend that is wrong about one key at once: a streamed write stores the
/// object when its first chunk arrives and ignores the rest, so the write that
/// commits last does not win whole.
class _FirstChunkOnlyBackend extends InMemoryBackend {
  @override
  Future<void> writeStream(
    String key,
    Stream<List<int>> byteStream, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    var stored = false;
    await for (final chunk in byteStream) {
      if (stored) continue;
      stored = true;
      await write(key, Uint8List.fromList(chunk), options);
    }
  }
}

SameKeyStack _sameKeyStack(InMemoryBackend backend) =>
    SameKeyStack(backend: backend, checkResidue: null, dispose: null);

ConditionsStack _stack({required bool conditions}) => ConditionsStack(
  backend: InMemoryBackend(conditions: conditions),
  files: null,
  dispose: null,
);

void _reports() {
  group('the reports', () {
    test('a backend that keeps every promise passes, and the total is the '
        'number of checks', () async {
      final suite = StorageBackendConformance(
        create: (_) => InMemoryBackend(),
        damageObject: (backend, key) =>
            (backend as InMemoryBackend).damageObject(key),
      );

      final report = await suite.run();

      expect(report.passed, isTrue, reason: report.toString());
      expect(report.total, suite.checks.length);
      expect(report.failures, isEmpty);
      expect(
        report.checks.where((check) => !check.applied).map((c) => c.name),
        [
          'listPage a volume is in no listing and no page where the stack hosts one',
          'materialize a missing key throws ObjectNotFoundError',
          'materialize materializeStream hands out a handle that no object operation sees, and stores nothing under its key',
          'materialize materializeStream takes a stream of a narrower type, a Stream<Uint8List>',
        ],
      );
      expect(report.toString(), startsWith('StorageBackend conformance: '));
      expect(report.toString(), contains('N/A   materialize'));
    }, timeout: t(30));

    test(
      'the conditions suite over a store with conditions applies the '
      'supported checks and passes the refused ones as not applicable',
      () async {
        final suite = ConditionsConformance(
          create: (_) => _stack(conditions: true),
        );

        final report = await suite.run();

        expect(report.passed, isTrue, reason: report.toString());
        expect(report.total, suite.checks.length);
        final applied = report.checks.where((check) => check.applied).length;
        final tagged = suite.checks.where(
          (check) => tagOf(check) == 'supported',
        );
        expect(applied, tagged.length);
        expect(applied, lessThan(report.total));
      },
    );

    test('the conditions suite over a store without conditions applies the '
        'refused checks', () async {
      final suite = ConditionsConformance(
        create: (_) => _stack(conditions: false),
      );

      final report = await suite.run();

      expect(report.passed, isTrue, reason: report.toString());
      final applied = report.checks.where((check) => check.applied).length;
      final tagged = suite.checks.where((check) => tagOf(check) == 'refused');
      expect(applied, tagged.length);
      expect(applied, greaterThan(0));
    });

    test('a backend that breaks one promise fails the check that names it '
        'and the other checks still run', () async {
      final suite = StorageBackendConformance(
        create: (_) => _CorruptingBackend(),
      );

      final report = await suite.run();

      expect(report.passed, isFalse);
      expect(report.total, suite.checks.length);
      expect(
        report.failures.map((check) => check.name),
        contains('round-trip write then read returns the same bytes'),
      );
      expect(
        report.checks.where((check) => check.passed && check.applied),
        isNotEmpty,
      );
      expect(report.toString(), contains('FAIL  round-trip write then read'));
    });

    test(
      'the same-key suite passes a backend that keeps every promise',
      () async {
        final suite = SameKeyConformance(
          create: (_) => _sameKeyStack(InMemoryBackend()),
          serializesStreams: false,
          reportsProgress: false,
        );

        final report = await suite.run();

        expect(report.passed, isTrue, reason: report.toString());
        expect(report.total, suite.checks.length);
        expect(report.failures, isEmpty);
      },
    );

    test('the same-key suite fails the checks of a backend that is wrong '
        'about one key at once', () async {
      final suite = SameKeyConformance(
        create: (_) => _sameKeyStack(_FirstChunkOnlyBackend()),
        serializesStreams: false,
        reportsProgress: false,
      );

      final report = await suite.run();

      expect(report.passed, isFalse);
      expect(report.total, suite.checks.length);
      expect(
        report.failures.map((check) => check.name),
        contains(
          'writes a streamed write that commits last wins whole over a '
          'buffered one',
        ),
      );
      expect(
        report.checks.where((check) => check.passed && check.applied),
        isNotEmpty,
      );
    });

    test('a check that never completes is failed by its bound and the next '
        'one runs', () async {
      final never = Completer<(CheckOutcome, String?)>();
      final checks = [
        ContractCheck(
          name: 'hangs',
          timeout: const Duration(milliseconds: 50),
          runner: () => never.future,
        ),
        ContractCheck(
          name: 'next',
          timeout: const Duration(seconds: 30),
          runner: () async => (CheckOutcome.passed, null),
        ),
      ];

      final report = await reportOf('hung', checks);

      expect(report.checks.map((check) => check.passed), [false, true]);
      expect(report.failures.single.name, 'hangs');
      expect(report.failures.single.detail, contains('did not finish within'));
    });

    test('a check a timeout gave up goes on by itself: its cleanup and '
        'tear-down run when its body ends, in its own world, and the next '
        'check is not touched', () async {
      final gate = Completer<void>();
      final cleaned = Completer<void>();
      var worlds = 0;
      final log = <String>[];
      final collected = collectChecks((s) {
        late String mine;
        s.setUp(() => mine = 'world ${++worlds}');
        s.tearDown(() {
          log.add('tearDown $mine');
          if (mine == 'world 1' && !cleaned.isCompleted) cleaned.complete();
        });
        s.check('hangs', () async {
          s.addCleanup(() => log.add('cleanup hangs $mine'));
          await gate.future;
          log.add('hangs ends in $mine');
        });
        s.check('next', () {
          s.addCleanup(() => log.add('cleanup next $mine'));
          log.add('next runs in $mine');
        });
      });
      final [hangs, next] = collected;
      final checks = [
        ContractCheck(
          name: hangs.name,
          timeout: const Duration(milliseconds: 20),
          runner: hangs.runWithReason,
        ),
        next,
      ];

      final report = await reportOf('abandoned', checks);

      expect(report.checks.map((check) => check.passed), [false, true]);
      expect(report.checks.first.detail, contains('did not finish within'));
      expect(log, [
        'next runs in world 2',
        'cleanup next world 2',
        'tearDown world 2',
      ]);
      gate.complete();
      await cleaned.future.boundedStep(
        const Duration(seconds: 2),
        'the abandoned check cleans up',
      );
      expect(log.skip(3), [
        'hangs ends in world 1',
        'cleanup hangs world 1',
        'tearDown world 1',
      ]);
    });

    test('the late failures of a check a timeout gave up raise nothing, '
        'however many there are', () async {
      final gate = Completer<void>();
      final bodyDone = Completer<void>();
      final check = collectChecks((s) {
        s.check('hangs', () async {
          await gate.future;
          s.expect(Future<void>.error(StateError('late 1')), kit.completes);
          s.expect(Future<void>.error(StateError('late 2')), kit.completes);
          s.expect(Future<void>.error(StateError('late 3')), kit.completes);
          if (!bodyDone.isCompleted) bodyDone.complete();
        });
      }).single;

      final report = await reportOf('abandoned', [
        ContractCheck(
          name: check.name,
          timeout: const Duration(milliseconds: 20),
          runner: check.runWithReason,
        ),
      ]);
      gate.complete();
      // An error left unhandled would fail this test when its turn comes.
      await bodyDone.future.boundedStep(
        const Duration(seconds: 2),
        'the abandoned check body ends',
      );
      await eventLoopTurn();

      expect(report.passed, isFalse);
    });

    test('a suite over a part-store engine passes, with the materialize check '
        'not applicable', () async {
      final suite = StorageBackendConformance(
        create: (_) => partStoreBackend(),
      );

      final report = await suite.run();

      expect(report.passed, isTrue, reason: report.toString());
      final notApplied = report.checks
          .where((check) => !check.applied)
          .map((c) => c.name);
      expect(
        notApplied,
        contains('materialize a missing key throws ObjectNotFoundError'),
      );
      expect(
        notApplied,
        contains(
          'materialize materializeStream hands out a handle that no object operation sees, and stores nothing under its key',
        ),
      );
      expect(report.toString(), contains('N/A   materialize'));
    }, timeout: t(30));

    // The snippet of the README's "Store somewhere else" section, with
    // `MyBackend` as `InMemoryBackend`.
    test('the README example runs', () async {
      final report = await StorageBackendConformance(
        create: (_) => InMemoryBackend(),
      ).run();
      if (!report.passed) throw StateError(report.toString());
    }, timeout: t(30));
  });
}

/// The kit's own promises: the bucket each suite names, the checks a user counts
/// on by name, and `memoryCellar`.
void _kitRules() {
  group('every suite names the bucket it builds a stack for', () {
    /// The bucket each suite gives its factory, once per check.
    Future<Set<String>> bucketsOf(
      List<ContractCheck> Function(StorageBackend Function(String bucket) make)
      checksOf,
    ) async {
      final given = <String>{};
      final checks = checksOf((bucket) {
        given.add(bucket);
        return InMemoryBackend();
      });
      for (final check in checks.take(3)) {
        await check.runWithReason();
      }
      return given;
    }

    test('it is one name, the same for all of them', () async {
      final suites =
          <
            String,
            List<ContractCheck> Function(StorageBackend Function(String) make)
          >{
            'StorageBackendConformance': (make) =>
                StorageBackendConformance(create: make).checks,
            'IdentityConformance': (make) =>
                IdentityConformance(create: make).checks,
            'ConditionsConformance': (make) => ConditionsConformance(
              create: (bucket) => ConditionsStack(backend: make(bucket)),
            ).checks,
            'SameKeyConformance': (make) => SameKeyConformance(
              create: (bucket) => SameKeyStack(backend: make(bucket)),
              serializesStreams: false,
              reportsProgress: false,
            ).checks,
            'KeyLocksConformance': (make) => KeyLocksConformance(
              create: (bucket) => KeyLocksStack(
                backend: make(bucket),
                openSecond: () async => make(bucket),
              ),
            ).checks,
          };
      for (final MapEntry(key: suite, value: checksOf) in suites.entries) {
        expect(await bucketsOf(checksOf), {conformanceBucket}, reason: suite);
      }
      expect(conformanceBucket, isNot(defaultBucketName));
    }, timeout: t(30));

    test('an encrypted stack that takes it keeps every promise', () async {
      final report = await ConditionsConformance(
        create: (bucket) => ConditionsStack(
          backend: encryptedOver(InMemoryBackend(), bucket: bucket),
        ),
      ).run();
      expect(report.passed, isTrue, reason: report.toString());
    }, timeout: t(30));

    test('an encrypted stack built for `default` is refused by each check that '
        'opens a cellar, with an error that names both buckets', () async {
      final report = await ConditionsConformance(
        create: (_) => ConditionsStack(
          backend: encryptedOver(InMemoryBackend(), bucket: defaultBucketName),
        ),
      ).run();
      expect(report.passed, isFalse);
      expect(
        report.failures.map((check) => check.name),
        everyElement(contains('Cellar')),
      );
      for (final failure in report.failures) {
        expect(
          failure.detail,
          allOf(
            contains('built for the bucket "$defaultBucketName"'),
            contains('"$conformanceBucket"'),
          ),
          reason: failure.name,
        );
      }
    }, timeout: t(30));
  });
  group('the kit says what it applied', () {
    test(
      'the identity suite over an EncryptedBackend whose inner backend moves '
      'applies the move check',
      () async {
        final suite = IdentityConformance(
          create: (bucket) => encryptedOver(InMemoryBackend(), bucket: bucket),
        );
        final check = suite.checks.singleWhere(
          (check) => check.name.startsWith('a move gives'),
        );
        final (outcome, reason) = await check.runWithReason();
        expect(outcome, isNot(CheckOutcome.notApplicable), reason: reason);
      },
    );

    test('the identity suite over a store without conditions applies no check '
        'and throws none', () async {
      final suite = IdentityConformance(
        create: (_) => InMemoryBackend(conditions: false),
      );
      for (final check in suite.checks) {
        final (outcome, reason) = await check.runWithReason();
        expect(
          outcome,
          CheckOutcome.notApplicable,
          reason: '${check.name}: $reason',
        );
      }
    });

    test(
      'the checks of a fixed capabilities object and of a range past the end '
      'exist by name',
      () {
        final names = [
          for (final check in StorageBackendConformance(
            create: (_) => InMemoryBackend(),
          ).checks)
            check.name,
        ];
        expect(
          names,
          containsAll([
            'capabilities is the same object on every read',
            'readRange a start at or past the end answers no bytes',
          ]),
        );
      },
    );

    test('memoryCellar opens, writes and reads', () async {
      final cellar = memoryCellar();
      addTearDown(cellar.dispose);
      await cellar.open();
      await cellar.write('k', Uint8List.fromList([1, 2, 3]));
      expect(await cellar.read('k'), Uint8List.fromList([1, 2, 3]));
    });

    test('memoryCellar has the default bucket that Cellar has', () {
      final cellar = memoryCellar();
      expect(cellar.defaultBucket, Cellar(name: 'app').defaultBucket);
      expect(cellar.bucketNames, [defaultBucketName]);
    });

    test('memoryCellar takes the configuration of an application', () async {
      final failures = <LifecycleFailure>[];
      final notices = <StorageNotice>[];
      var asked = 0;
      final cellar = memoryCellar(
        buckets: {
          'main': const BucketConfig(checksum: true, verifyReads: true),
          'plain': const BucketConfig(
            encryptionMode: EncryptionMode.none,
            excludeFromBackup: true,
            durability: Durability.strict,
          ),
          'cache': BucketConfig(
            lifecycle: Lifecycle.cache(
              maxBytes: 0,
              canEvict: (_) => throw StateError('refused'),
            ),
          ),
        },
        defaultBucket: 'main',
        keyPrefix: 'user/ada',
        encryption: testEncryption(),
        onLifecycleError: failures.add,
        onNotice: notices.add,
        trustedNow: () async {
          asked++;
          return DateTime.utc(2026);
        },
      );
      addTearDown(cellar.dispose);
      await cellar.open();
      expect(cellar.bucketNames, ['main', 'plain', 'cache']);
      expect(cellar.defaultBucket, 'main');
      expect(cellar.keyPrefix, 'user/ada');
      expect(notices, isEmpty);

      final bytes = Uint8List.fromList([1, 2, 3]);
      await cellar.write('k', bytes);
      await cellar.write('k', bytes, bucket: 'plain');
      await cellar.write('k', bytes, bucket: 'cache');
      expect((await cellar.head('k'))!.encrypted, isTrue);
      expect((await cellar.head('k', bucket: 'plain'))!.encrypted, isFalse);
      expect(await cellar.verify('k'), VerifyOutcome.verified);
      expect(
        await cellar.verify('k', bucket: 'plain'),
        VerifyOutcome.noChecksum,
      );

      await cellar.runLifecycle();
      expect(await cellar.exists('k', bucket: 'cache'), isTrue);
      expect(failures.map((f) => (f.bucket, f.key)).toSet(), {('cache', 'k')});
      expect(asked, greaterThan(0));
    });
  });
}
