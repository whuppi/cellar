/// Holds the file-name rule of the file system: the frozen examples, the total
/// encoding of any text, the split of a long name, the strict inverse, the
/// records, and the properties over generated keys.
library;

import 'dart:math';

import 'package:cellar/src/backends/file_system/format/file_system_names.dart';
import 'package:cellar/src/contract/errors.dart' show InvalidKeyError;
import 'package:cellar/src/rules/key_validation.dart'
    show encryptedStateKey, stateKey;
import 'package:test/test.dart';

/// The device stems, typed again here so no test reads the constant it checks.
const _devices = {
  'con', 'prn', 'aux', 'nul', //
  'com0',
  'com1',
  'com2',
  'com3',
  'com4',
  'com5',
  'com6',
  'com7',
  'com8',
  'com9',
  'lpt0',
  'lpt1',
  'lpt2',
  'lpt3',
  'lpt4',
  'lpt5',
  'lpt6',
  'lpt7',
  'lpt8',
  'lpt9',
};

/// The alphabet a name may hold: every name is built from these characters.
final RegExp _nameChars = RegExp(r'^[a-z0-9._!-]+$');

/// The composed and the decomposed spelling of one letter.
const _composedE = '\u00e9';
const _decomposedE = 'e\u0301';

/// The fixed seed of the generated keys.
const _seed = 7;

/// How many generated keys each round-trip and invariant test reads.
const _keyCount = 3000;

const _alphabetAll =
    'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-';
const _alphabetFirst =
    'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789';

/// Stems a generated segment starts with, so the device and cellar shapes come
/// up often.
const _stems = [
  'con',
  'CON',
  'aux.',
  'AUX',
  'nul.txt',
  'com1',
  'LPT9',
  'x.META.JSON',
  'v1.',
  'Photos',
  'IMG_1.JPG',
  'x.cellar_write.',
  '.hidden',
  'My File.txt',
  '..',
];

/// The frozen table: each key and the names it takes, one row each.
const _frozen = <String, List<String>>{
  'sunset': ['sunset'],
  'aA': ['a!a'],
  'aa': ['aa'],
  'IMG_1.JPG': ['!i!m!g_1.!j!p!g'],
  'v1.': ['v1.!'],
  'aux.txt': ['!!aux.txt'],
  'AUX': ['!a!u!x'],
  'nul': ['!!nul'],
  'AUX.': ['!a!u!x.!'],
  'con.': ['!!con.!'],
  'CON': ['!c!o!n'],
  'Aux': ['!aux'],
  'com1': ['!!com1'],
  'lpt9.log': ['!!lpt9.log'],
  'com10': ['com10'],
  'conx': ['conx'],
  'x.META.JSON': ['x.!m!e!t!a.!j!s!o!n'],
  'a-b_c': ['a-b_c'],
  'a/bB': ['a', 'b!b'],
  'Photos/x': ['!photos', 'x'],
  'photos/y': ['photos', 'y'],
  'My File.txt': ['!my!_20!file.txt'],
  '.hidden': ['!_2ehidden'],
  '..': ['!_2e.!'],
  '.': ['!_2e!'],
  '': ['!'],
  'a//b': ['a', '!', 'b'],
  '/x': ['!', 'x'],
  'a:b': ['a!_3ab'],
  r'a\b': ['a!_5cb'],
  'a!b': ['a!_21b'],
  'a\nb': ['a!_0ab'],
  'a\u0000b': ['a!_00b'],
  _composedE: ['!_c3!_a9'],
  _decomposedE: ['e!_cc!_81'],
  '\u{1F600}': ['!_f0!_9f!_98!_80'],
  '.cellar': ['!_2ecellar'],
  '.cellar/format': ['!_2ecellar', 'format'],
};

/// The inverses that are not rows of the table: a name that an escape spells,
/// a device prefix on a name whose stem is a device, the records, and the
/// empty key.
const _inverses = <List<String>, String>{
  ['!!con']: 'con',
  ['a!b']: 'aB',
  ['a', '!a']: 'a/A',
  ['!']: '',
};

/// Names keyOf must refuse, one row each, labelled by the shape they hold.
final _nearMisses = <String, List<String>>{
  'a bare upper-case name': ['!AA'],
  'a trailing escape with no letter': ['a!'],
  'a device prefix on a plain name': ['!!foo'],
  'a device name with no escape': ['nul'],
  'a device stem with no escape, with an extension': ['aux.txt'],
  'a raw capital': ['AA'],
  'a trailing dot with no escape': ['v1.'],
  'an escape before a capital letter': ['!a!a.'],
  'a split marker at the end of the last name': ['abc!-'],
  'a split marker at the start of the first name': ['!-abc'],
  'a raw slash inside a name': ['a/b'],
  'an escaped slash': ['!_2f'],
  'a stranger starting with a dot': ['.DS_Store'],
  'an unescaped leading dot': ['.cellar'],
  'a record that is not lower case': ['.cellar-State'],
  'a record that ends in a dot': ['.cellar-state.'],
  'a record followed by a segment': [stateKey, 'x'],
  'a hex digit in upper case': ['a!_C3!_a9'],
  'an escape of a character that needs none': ['a!_41'],
  'a byte that is not UTF-8': ['!_c3'],
  'an encoded surrogate': ['!_ed!_a0!_80'],
  'a bad hex pair': ['a!_zz'],
  'an empty list': [],
  'an empty name': [''],
  'a needless split': ['${'a' * 100}!-', '!-${'a' * 5}'],
  'a split in the wrong place': ['${'a' * 100}!-', '!-${'a' * 146}'],
  'a first piece with no second piece': ['${'a' * 241}!-'],
};

/// The lengths that matter for the cut: 245 is the last whole name, 241 the
/// piece, and their multiples.
const _boundaryLengths = [
  240,
  241,
  242,
  244,
  245,
  246,
  247,
  481,
  482,
  483,
  486,
  490,
  491,
  492,
  722,
  723,
  724,
];

/// A random code point of any text, never a surrogate and never a slash.
int _randomRune(Random random) {
  while (true) {
    final rune = random.nextInt(0x110000);
    if (rune >= 0xd800 && rune <= 0xdfff) continue;
    if (rune == 0x2f) continue;
    return rune;
  }
}

String _randomUnicode(Random random, int length) => String.fromCharCodes([
  for (var i = 0; i < length; i++) _randomRune(random),
]);

String _randomSegment(Random random) {
  if (random.nextInt(4) == 0) {
    return _randomUnicode(random, random.nextInt(8));
  }
  final stem = random.nextInt(3) == 0
      ? _stems[random.nextInt(_stems.length)]
      : '';
  final target = _targetLength(random);
  final buffer = StringBuffer(
    stem.isEmpty ? _alphabetFirst[random.nextInt(_alphabetFirst.length)] : stem,
  );
  while (buffer.length < target) {
    buffer.write(_alphabetAll[random.nextInt(_alphabetAll.length)]);
  }
  if (random.nextInt(8) == 0) buffer.write('.');
  return buffer.toString();
}

int _targetLength(Random random) {
  switch (random.nextInt(10)) {
    case 0:
      return 240 + random.nextInt(11);
    case 1:
      return 480 + random.nextInt(13);
    case 2:
      return 720 + random.nextInt(11);
    case 3:
      return 1 + random.nextInt(300);
    default:
      return 1 + random.nextInt(30);
  }
}

String _randomKey(Random random) {
  final count = 1 + random.nextInt(4);
  return List.generate(count, (_) => _randomSegment(random)).join('/');
}

/// Checks the names of [key] for the invariants, and the cellar shapes too.
void _checkNames(String key, List<String> names) {
  for (final name in names) {
    expect(_nameChars.hasMatch(name), isTrue, reason: 'bad character in $name');
    expect(name.endsWith('.'), isFalse, reason: 'trailing dot in $name');
    expect(
      _devices.contains(name.split('.').first),
      isFalse,
      reason: 'device stem in $name',
    );
    expect(name.length, lessThanOrEqualTo(245), reason: 'long piece in $name');
    if (name.startsWith('.')) {
      expect(names, [name], reason: 'a dot name that is no record: $name');
    }
    if (name.endsWith('.meta.json')) {
      expect(
        key.endsWith('.meta.json'),
        isTrue,
        reason: 'sidecar shape in $key',
      );
    }
    for (final shape in ['.cellar_write.', '.cellar_tombstone.']) {
      if (name.contains(shape)) {
        expect(key.contains(shape), isTrue, reason: '$shape in $key');
      }
    }
  }
}

/// Registers the file-name tests.
void registerFileSystemNamesTests() {
  group('the frozen table', () {
    for (final row in _frozen.entries) {
      test('${row.key} is ${row.value}', () {
        expect(pathOf(row.key), row.value);
        expect(keyOf(row.value), row.key);
      });
    }
  });

  group('the records', () {
    test('each record is its own name both ways', () {
      for (final record in [
        stateKey,
        encryptedStateKey,
        '.cellar-later',
        '.cellar-journal-2',
      ]) {
        expect(pathOf(record), [record]);
        expect(keyOf([record]), record);
      }
    });

    test('a record inside a key is an ordinary dot segment', () {
      expect(pathOf('x/$stateKey'), ['x', '!_2ecellar-state']);
      expect(pathOf('x/.cellar-later'), ['x', '!_2ecellar-later']);
    });

    test('a record whose key is no safe file name is escaped, both ways', () {
      final long = '.cellar-${'a' * 240}';
      for (final (record, names) in [
        ('.cellar-Later', ['!_2ecellar-!later']),
        ('.cellar-later.', ['!_2ecellar-later.!']),
        ('.cellar-later.meta.json', ['!_2ecellar-later.meta.json']),
        ('.cellar-', ['!_2ecellar-']),
        (long, pathOf(long)),
      ]) {
        expect(pathOf(record), names, reason: record);
        expect(names.first, startsWith('!_2e'), reason: record);
        expect(keyOf(names), record);
      }
    });
  });

  group('the total encoding', () {
    test('a segment outside the alphabet gives a name, not an error', () {
      expect(fileNameOf('a b'), 'a!_20b');
      expect(fileNameOf(''), '!');
      expect(pathOf('A/B/'), ['!a', '!b', '!']);
    });

    test('a lone surrogate has no UTF-8 form and is refused', () {
      expect(() => pathOf('a\uD800'), throwsA(isA<InvalidKeyError>()));
      expect(() => fileNameOf('\uDC00'), throwsA(isA<InvalidKeyError>()));
    });

    test('a key of one segment gives the name of that segment', () {
      for (final key in ['aA', 'x.META.JSON', 'AUX.', 'My File.txt']) {
        expect(pathOf(key), [fileNameOf(key)]);
      }
    });
  });

  group('the split of a name over 245', () {
    test('245 stays whole', () {
      final key = 'a' * 245;
      expect(pathOf(key), [key]);
      expect(keyOf([key]), key);
    });

    test('246 is cut into 241 and 5', () {
      final key = 'a' * 246;
      expect(pathOf(key), ['${'a' * 241}!-', '!-${'a' * 5}']);
      expect(keyOf(pathOf(key)), key);
    });

    test('200 capitals are cut across an escape', () {
      final key = 'A' * 200;
      expect(pathOf(key), ['${'!a' * 120}!!-', '!-a${'!a' * 79}']);
      expect(keyOf(pathOf(key)), key);
    });

    test('a device prefix is counted before the cut', () {
      final key = 'nul.${'a' * 300}';
      final names = pathOf(key);
      expect(names.first.startsWith('!!nul.'), isTrue);
      expect(keyOf(names), key);
    });

    test('a cut inside an escape of a byte is read back', () {
      final key = _composedE * 130;
      expect(keyOf(pathOf(key)), key);
    });
  });

  group('the segment inverse', () {
    test('one segment comes back from its pieces', () {
      expect(segmentOf(['a!a']), 'aA');
      expect(segmentOf(['!a!a']), 'AA');
      expect(segmentOf(['!!con.!']), 'con.');
      expect(segmentOf(pathOf('A' * 200)), 'A' * 200);
    });

    test('pieces that are no segment give null', () {
      expect(segmentOf([]), isNull);
      expect(segmentOf(['a', 'b']), isNull);
      expect(segmentOf(['x!-', '!-y']), isNull);
      expect(segmentOf(['a!-']), isNull);
    });
  });

  group('the round trip over generated keys', () {
    final random = Random(_seed);
    final keys = List.generate(_keyCount, (_) => _randomKey(random));

    test(
      'keyOf takes pathOf back to the key, over ASCII and all of Unicode',
      () {
        for (final key in keys) {
          expect(keyOf(pathOf(key)), key, reason: 'the key $key');
        }
      },
    );

    test('every boundary length round-trips in each shape', () {
      for (final length in _boundaryLengths) {
        final shapes = [
          'a' * length,
          'A' * length,
          ('Ab' * length).substring(0, length),
          '${'A' * (length - 1)}.',
          '${'a' * (length - 1)}.',
          _composedE * length,
        ];
        for (final segment in shapes) {
          expect(keyOf(pathOf(segment)), segment, reason: 'length $length');
        }
      }
    });
  });

  group('the invariants over the names', () {
    final random = Random(_seed);
    final keys = List.generate(_keyCount, (_) => _randomKey(random));

    test('no name holds a character outside the name alphabet, a trailing dot or a device stem', () {
      for (final key in keys) {
        _checkNames(key, pathOf(key));
      }
    });

    test('two different keys never give names equal after lowering', () {
      final owner = <String, String>{};
      for (final key in keys) {
        final lowered = pathOf(key).join('/').toLowerCase();
        expect(
          owner.putIfAbsent(lowered, () => key),
          key,
          reason: 'the names of $key match another key',
        );
      }
    });

    test('the case twins and the spellings of one letter are two keys', () {
      final twins = [
        'aA',
        'aa',
        'Photos/x',
        'photos/x',
        'AUX',
        'aux',
        'x.META.JSON',
        'x.meta.json',
        _composedE,
        _decomposedE,
        '.hidden',
        'hidden',
      ];
      final owner = <String, String>{};
      for (final key in twins) {
        final lowered = pathOf(key).join('/').toLowerCase();
        expect(owner.putIfAbsent(lowered, () => key), key);
      }
    });

    test(
      'a cellar shape in a name needs that shape in lower case in the key',
      () {
        const shapes = [
          'x.META.JSON',
          'X.CELLAR_WRITE.y',
          'x.cellar_write.y',
          'x.cellar_tombstone.y',
        ];
        for (final key in shapes) {
          _checkNames(key, pathOf(key));
        }
        expect(pathOf('x.META.JSON').last.endsWith('.meta.json'), isFalse);
        expect(
          pathOf('X.CELLAR_WRITE.y').last.contains('.cellar_write.'),
          isFalse,
        );
      },
    );

    test('the traversal keys stay inside the bucket', () {
      const traversal = [
        '..',
        '/x',
        'a//b',
        '.cellar/format',
        '../x',
        'a/../b',
        './x',
        '.',
      ];
      for (final key in traversal) {
        for (final name in pathOf(key)) {
          expect(name.contains('/'), isFalse, reason: '$key gives $name');
          expect(
            name == '.' || name == '..',
            isFalse,
            reason: '$key gives $name',
          );
          expect(name, isNot('.cellar'), reason: key);
        }
      }
    });
  });

  group('the near misses', () {
    for (final row in _nearMisses.entries) {
      test('keyOf refuses ${row.key}', () {
        expect(keyOf(row.value), isNull);
      });
    }

    for (final row in _inverses.entries) {
      test('keyOf reads ${row.key} as "${row.value}"', () {
        expect(keyOf(row.key), row.value);
      });
    }
  });
}
