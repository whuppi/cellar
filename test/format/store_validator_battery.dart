import 'package:cellar/src/format/spec_types.dart';
import 'package:test/test.dart';

import 'store_validator.dart';

const _inner = RecordSpec(
  'inner',
  fields: [
    FieldSpec('x', types: {JsonType.integer}),
  ],
);

const _sample = RecordSpec(
  'sample',
  fields: [
    FieldSpec('id', types: {JsonType.string}, pattern: r'^r[0-9a-f]{32}$'),
    FieldSpec('n', types: {JsonType.integer, JsonType.nullValue}),
    FieldSpec(
      'opt',
      types: {JsonType.string},
      presence: Presence.optional,
      absentMeans: 'no option',
    ),
    FieldSpec('inner', types: {JsonType.object}, record: _inner),
  ],
);

const _id = 'r0123456789abcdef0123456789abcdef';

const _spec = StoreSpec(
  owner: 'sample',
  major: 2,
  minor: 0,
  names: [
    NameRule('exact', pattern: r'^a$', nameClass: NameClass.owned),
    NameRule('letters', pattern: r'^[a-z]+$', nameClass: NameClass.owned),
  ],
);

void registerStoreValidatorTests() {
  group('validateRecord', () {
    test('a conforming record has no problems', () {
      expect(
        validateRecord(_sample, {
          'id': _id,
          'n': null,
          'inner': {'x': 1},
        }),
        isEmpty,
      );
    });

    test('a value that is not a map is a problem', () {
      expect(validateRecord(_sample, 'text'), ['sample is not a map']);
    });

    test('a required field that is absent is a problem', () {
      expect(
        validateRecord(_sample, {'n': 1, 'inner': <String, Object?>{}}),
        contains('sample: required field id is absent'),
      );
    });

    test('an optional field may be absent', () {
      expect(
        validateRecord(_sample, {
          'id': _id,
          'n': 1,
          'inner': {'x': 1},
        }),
        isEmpty,
      );
    });

    test('a field the spec does not list is a problem', () {
      expect(
        validateRecord(_sample, {
          'id': _id,
          'n': 1,
          'inner': {'x': 1},
          'zz': 1,
        }),
        contains('sample: field zz is not in the spec'),
      );
    });

    test('a value of a type the field does not allow is a problem', () {
      expect(
        validateRecord(_sample, {
          'id': 1,
          'n': 1,
          'inner': {'x': 1},
        }),
        contains('sample.id is integer, and the spec allows string'),
      );
    });

    test('a string that does not match its pattern is a problem', () {
      expect(
        validateRecord(_sample, {
          'id': 'r-not-hex',
          'n': 1,
          'inner': {'x': 1},
        }),
        contains('sample.id does not match ^r[0-9a-f]{32}\$'),
      );
    });

    test('a nested record problem is prefixed with the field name', () {
      final problems = validateRecord(_sample, {
        'id': _id,
        'n': 1,
        'inner': {'x': 'bad'},
      });
      expect(problems, hasLength(1));
      expect(problems.single, startsWith('inner.inner.x is string'));
    });
  });

  group('validateNames', () {
    test('a name matching one rule is matched; a name matching none is '
        'foreign', () {
      final verdict = validateNames(
        _spec,
        ['b', 'Z'],
        reservedPrefixes: const ['.cellar/'],
      );
      expect(verdict.problems, isEmpty);
      expect(verdict.matched.keys, unorderedEquals(['b']));
      expect(verdict.matched['b']!.id, 'letters');
      expect(verdict.foreign, ['Z']);
    });

    test('a name matching two rules is a problem', () {
      final verdict = validateNames(
        _spec,
        ['a'],
        reservedPrefixes: const ['.cellar/'],
      );
      expect(verdict.problems.single, 'a matches 2 rules: exact, letters');
      expect(verdict.matched, isEmpty);
    });

    test(
      'a name under a reserved prefix that matches no rule is a problem',
      () {
        final verdict = validateNames(
          _spec,
          ['.cellar/stray'],
          reservedPrefixes: const ['.cellar/'],
        );
        expect(
          verdict.problems.single,
          '.cellar/stray lies under a reserved folder and matches no rule',
        );
        expect(verdict.foreign, isEmpty);
      },
    );

    test('a stranger named by the caller under a reserved prefix is foreign, '
        'and the default still flags it', () {
      final flagged = validateNames(
        _spec,
        ['.cellar/later'],
        reservedPrefixes: const ['.cellar/'],
      );
      expect(flagged.problems, hasLength(1));

      final named = validateNames(
        _spec,
        ['.cellar/later'],
        reservedPrefixes: const ['.cellar/'],
        strangers: const ['.cellar/later'],
      );
      expect(named.problems, isEmpty);
      expect(named.foreign, ['.cellar/later']);
    });
  });
}
