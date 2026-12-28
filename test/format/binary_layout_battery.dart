/// The byte layout codec: the clock file's layout round-trips, a value that does
/// not fit, a missing field, a given constant, an unknown name and a field past
/// the length are refused on encode, and a wrong constant is reported on read.
library;

import 'dart:typed_data';

import 'package:cellar/src/format/binary_layout.dart';
import 'package:cellar/src/format/record_check.dart' show FormatSpecViolation;
import 'package:cellar/src/format/spec_types.dart';
import 'package:cellar/src/format/specs/file_system/format_2_0.dart'
    show fileSystemClockLayout2_0;
import 'package:test/test.dart';

/// A one-byte field in a two-byte layout, for the width and length cases.
const BinaryLayout _small = BinaryLayout(
  'small',
  length: 2,
  fields: [BinaryField('v', offset: 0, width: 1)],
);

/// A field of two bytes that runs past a one-byte layout.
const BinaryLayout _past = BinaryLayout(
  'past',
  length: 1,
  fields: [BinaryField('v', offset: 0, width: 2)],
);

/// A layout with a constant field, for the constant cases: the clock file's
/// layout has none, so these tests build their own.
const BinaryLayout _constant = BinaryLayout(
  'constant',
  length: 2,
  fields: [
    BinaryField('tag', offset: 0, width: 1, constant: 7),
    BinaryField('v', offset: 1, width: 1),
  ],
);

void registerBinaryLayoutTests() {
  group('the byte layout codec', () {
    test('the clock file round-trips: its commit count and its zero field', () {
      final bytes = encodeLayout(fileSystemClockLayout2_0, {
        'epoch': 0,
        'commits': 258,
      });
      expect(bytes, hasLength(16));
      expect(decodeLayout(fileSystemClockLayout2_0, bytes), {
        'epoch': 0,
        'commits': 258,
      });
      expect(layoutProblems(fileSystemClockLayout2_0, bytes), isEmpty);
    });

    test('a value too wide for its field is refused', () {
      expect(
        () => encodeLayout(_small, {'v': 300}),
        throwsA(
          isA<FormatSpecViolation>().having(
            (e) => e.problems.join(),
            'problems',
            contains('field v holds 300, which does not fit 1 bytes'),
          ),
        ),
      );
      expect(
        () => encodeLayout(_small, {'v': -1}),
        throwsA(isA<FormatSpecViolation>()),
      );
    });

    test('a missing field is refused', () {
      expect(
        () => encodeLayout(fileSystemClockLayout2_0, {}),
        throwsA(
          isA<FormatSpecViolation>().having(
            (e) => e.problems.join(),
            'problems',
            contains('field commits is absent'),
          ),
        ),
      );
    });

    test('a given constant field is refused', () {
      expect(
        () => encodeLayout(_constant, {'tag': 7, 'v': 1}),
        throwsA(
          isA<FormatSpecViolation>().having(
            (e) => e.problems.join(),
            'problems',
            contains('constant field tag is given'),
          ),
        ),
      );
    });

    test('an unknown name is refused', () {
      expect(
        () =>
            encodeLayout(fileSystemClockLayout2_0, {'commits': 1, 'bogus': 2}),
        throwsA(
          isA<FormatSpecViolation>().having(
            (e) => e.problems.join(),
            'problems',
            contains('field bogus is not in the spec'),
          ),
        ),
      );
    });

    test('a field past the layout length is refused', () {
      expect(
        () => encodeLayout(_past, {'v': 1}),
        throwsA(
          isA<FormatSpecViolation>().having(
            (e) => e.problems.join(),
            'problems',
            contains('field v lies beyond the length'),
          ),
        ),
      );
    });

    test('a wrong constant on read is reported, not thrown', () {
      final bytes = Uint8List(2)..[0] = 3;
      expect(layoutProblems(_constant, bytes), [
        'constant: field tag reads 3, and the spec fixes 7',
      ]);
    });

    // Red proof (a): the count written big-endian by hand reads back as a
    // different number, so byte order is applied on both sides.
    test('byte order is applied: a big-endian count by hand reads back as '
        'another number', () {
      final written = encodeLayout(fileSystemClockLayout2_0, {
        'epoch': 0,
        'commits': 258,
      });
      expect(decodeLayout(fileSystemClockLayout2_0, written)['commits'], 258);
      final bigEndian = Uint8List(16)
        ..[15] = 0x02
        ..[14] = 0x01;
      expect(
        decodeLayout(fileSystemClockLayout2_0, bigEndian)['commits'],
        isNot(258),
      );
    });
  });
}
