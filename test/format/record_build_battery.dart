/// Holds every record cellar builds to its spec: a field the spec does not list
/// cannot be written, a carried field cannot take a spec field's name, and a
/// nested record is built with exactly the spec its field names.
library;

import 'dart:convert';

import 'package:cellar/src/backends/file_system/format/sidecar.dart';
import 'package:cellar/src/format/mark_law.dart' show readerField, writerField;
import 'package:cellar/src/format/record_check.dart';
import 'package:cellar/src/format/spec_types.dart';
import 'package:cellar/src/format/specs/cellar_state/format_1_0.dart';
import 'package:cellar/src/format/specs/encryption/format_2_0.dart';
import 'package:cellar/src/format/specs/file_system/format_2_0.dart';
import 'package:cellar/src/format/specs/indexed_db/format_2_0.dart';
import 'package:cellar/src/format/specs/part_store/format_1_0.dart';
import 'package:test/test.dart';

/// Every record spec the code builds through, with its name for messages.
final List<(String, RecordSpec)> _builtRecords = [
  ('sidecar', fileSystemSidecar2_0),
  ('previous entry', fileSystemPreviousEntry2_0),
  ('body identity', fileSystemBody2_0),
  ('file-system format mark', fileSystemFormatMark2_0),
  ('objects row', indexedDbObjectsRow2_0),
  ('indexed-db format mark', indexedDbFormatMark2_0),
  ('volume row', indexedDbVolumeRow2_0),
  ('tombstone row', indexedDbTombstoneRow2_0),
  ('encryption state mark', encryptionStateMark2_0),
  ('part-store object record', partStoreObjectRecord1_0),
  ('part-store format mark', partStoreFormatMark1_0),
  ('bucket state', cellarStateRecord1_0),
];

/// A previous entry with no body, built as the sidecar builds one.
BuiltRecord _builtPreviousEntry() => buildRecord(fileSystemPreviousEntry2_0, {
  'v': 1,
  'contentType': null,
  'metadata': <String, String>{},
  'body': null,
});

void registerRecordBuildTests() {
  group('a whole number is an integer on every compiler', () {
    const spec = RecordSpec(
      'counted',
      fields: [
        FieldSpec('n', types: {JsonType.integer}),
      ],
    );

    test(
      'a whole number read as a double is an integer, and a fraction is not',
      () {
        expect(recordProblems(spec, {'n': 1}), isEmpty);
        expect(recordProblems(spec, {'n': 1.0}), isEmpty);
        expect(recordProblems(spec, {'n': 0.0}), isEmpty);
        expect(recordProblems(spec, {'n': 1.5}), isNotEmpty);
        expect(recordProblems(spec, {'n': double.nan}), isNotEmpty);
        expect(recordProblems(spec, {'n': 9007199254740994.0}), isNotEmpty);
      },
    );
  });

  group('a record cannot be built with a field its spec does not list', () {
    for (final (name, spec) in _builtRecords) {
      test('$name refuses a field it does not list, and names it', () {
        expect(
          () => buildRecord(spec, {'x': 1}),
          throwsA(
            isA<FormatSpecViolation>().having(
              (e) => e.problems,
              'problems',
              contains('${spec.name}: field x is not in the spec'),
            ),
          ),
        );
      });
    }

    test('the violation is an Error, a bug in cellar, not an exception', () {
      expect(
        () => buildRecord(fileSystemFormatMark2_0, {'v': 2, 'x': 1}),
        throwsA(isA<Error>()),
      );
    });
  });

  group('carried fields', () {
    test('a carried name that is a spec field of the target is refused', () {
      final carried = decodeRecord(cellarStateRecord1_0, {
        'v': 1,
        'born': 9,
      }).carried;
      expect(
        () => buildRecord(fileSystemFormatMark2_0, {
          'v': 2,
          'born': 2,
          'minor': 0,
        }, carried: carried),
        throwsA(
          isA<FormatSpecViolation>().having(
            (e) => e.problems,
            'problems',
            contains('format mark: carried field born is a field of the spec'),
          ),
        ),
      );
    });

    test('carried fields come first unless the spec sets carriedLast', () {
      final carried = decodeRecord(cellarStateRecord1_0, {
        'laterField': 1,
      }).carried;
      final first = buildRecord(fileSystemFormatMark2_0, {
        'v': 2,
        'born': 2,
        'minor': 0,
      }, carried: carried);
      expect(first.map.keys.first, 'laterField');
      final last = buildRecord(fileSystemSidecar2_0, {
        'v': 1,
        'contentType': null,
        'metadata': <String, String>{},
        'body': null,
      }, carried: carried);
      expect(last.map.keys.last, 'laterField');
    });
  });

  group('what this build obeys and never writes is no field of its spec', () {
    void expectCarried(
      RecordSpec spec,
      Map<String, Object?> written,
      String name,
    ) {
      expect([
        for (final field in spec.fields) field.name,
      ], isNot(contains(name)));
      final decoded = decodeRecord(spec, {...written, name: 7});
      expect(decoded.carried.fields, {name: 7});
      expect(buildRecord(spec, written, carried: decoded.carried).map, {
        ...written,
        name: 7,
      });
    }

    for (final (label, spec) in [
      ('file-system', fileSystemFormatMark2_0),
      ('indexed-db', indexedDbFormatMark2_0),
      ('encryption', encryptionStateMark2_0),
      ('part-store', partStoreFormatMark1_0),
    ]) {
      test('writer and reader of the $label mark are carried', () {
        for (final name in [writerField, readerField]) {
          expectCarried(spec, {'v': 1, 'born': 1, 'minor': 0}, name);
        }
      });
    }

    test('partSize of an objects row is carried', () {
      expectCarried(indexedDbObjectsRow2_0, {
        'size': 0,
        'contentType': null,
        'metadata': <String, String>{},
        'writtenAt': 1,
        'agedFrom': null,
        'generation': '0' * 16,
        'lease': '0' * 16,
        'partCount': 0,
        'crc32': null,
      }, 'partSize');
    });
  });

  group('nested records', () {
    test('a raw map given for a nested field is refused', () {
      expect(
        () => buildRecord(fileSystemSidecar2_0, {
          'v': 1,
          'contentType': null,
          'metadata': <String, String>{},
          'body': {'size': 1, 'modified': 2},
        }),
        throwsA(
          isA<FormatSpecViolation>().having(
            (e) => e.problems.join(),
            'problems',
            contains('is a nested record'),
          ),
        ),
      );
    });

    test('a nested record built with another spec is refused', () {
      expect(
        () => buildRecord(fileSystemSidecar2_0, {
          'v': 1,
          'contentType': null,
          'metadata': <String, String>{},
          'body': _builtPreviousEntry(),
        }),
        throwsA(
          isA<FormatSpecViolation>().having(
            (e) => e.problems.join(),
            'problems',
            contains('built with another spec'),
          ),
        ),
      );
    });

    test('a nested record carries its own unknown fields, kept on encode and '
        'on parse', () {
      final body = BodyIdentity(
        size: 3,
        modified: 5,
        carried: decodeRecord(fileSystemBody2_0, {
          'size': 3,
          'modified': 5,
          'future': 'y',
        }).carried,
      );
      final sidecar = Sidecar(
        current: SidecarEntry(
          contentType: 'c/t',
          metadata: const {},
          body: body,
        ),
      );
      final bytes = sidecar.encode();
      final json = jsonDecode(utf8.decode(bytes)) as Map<String, Object?>;
      expect((json['body']! as Map)['future'], 'y');
      final parsed = Sidecar.parse(bytes)!;
      expect(parsed.current.body!.carried.fields, {'future': 'y'});
    });

    test('the sidecar and previous entry decode their own unknown fields', () {
      final decoded = decodeRecord(fileSystemSidecar2_0, {
        'v': 1,
        'contentType': null,
        'metadata': <String, String>{},
        'laterTop': true,
        'previous': {
          'v': 1,
          'contentType': null,
          'metadata': <String, String>{},
          'laterPrevious': 2,
        },
      });
      expect(decoded.carried.fields, {'laterTop': true});
      expect(decoded.nested('previous')!.carried.fields, {'laterPrevious': 2});
    });

    test('the validator stays strict on a nested unknown field', () {
      final problems = recordProblems(fileSystemSidecar2_0, {
        'v': 1,
        'contentType': null,
        'metadata': <String, String>{},
        'previous': {
          'v': 1,
          'contentType': null,
          'metadata': <String, String>{},
          'body': null,
          'laterPrevious': 2,
        },
      });
      expect(
        problems,
        contains(
          'previous.previous entry: field laterPrevious is not in the '
          'spec',
        ),
      );
    });
  });
}
