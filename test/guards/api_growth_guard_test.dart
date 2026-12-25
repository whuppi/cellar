// vm-only: reads the sources of lib with dart:io, and parses them.
@TestOn('vm')
library;

import 'package:analyzer/dart/ast/ast.dart';
import 'package:test/test.dart';

import 'api_surface.dart';

/// What each public enum and sealed type tells an application about a later 2.x:
/// whether it can grow. After a release the sentence is a promise, so a change of
/// one is a change of this file.

const _valueSentence =
    'A minor version may add a value; switch with a default.';
const _subtypeSentence = 'A minor version may add a subtype';
const _closedSentence = 'Closed: no minor adds a subtype.';

/// Whether a minor version may add a subtype to each public sealed type.
const _sealedMayGrow = {
  'Volume': true,
  'CellarChange': true,
  'MaterializedObject': false,
  'StoredBytesReport': false,
};

void main() {
  test('every public enum says that a minor version may add a value', () {
    final silent = [
      for (final MapEntry(key: name, value: declaration)
          in publicDeclarations.entries)
        if (declaration is EnumDeclaration &&
            !docTextOf(declaration).contains(_valueSentence))
          name,
    ];
    expect(silent, isEmpty, reason: 'the doc of each needs: $_valueSentence');
    expect(publicDeclarations.values.whereType<EnumDeclaration>(), isNotEmpty);
  });

  test('every public sealed type says whether it can grow, as the table '
      'does', () {
    final said = {
      for (final MapEntry(key: name, value: declaration)
          in publicDeclarations.entries)
        if (declaration is ClassDeclaration &&
            declaration.sealedKeyword != null)
          name: switch ((
            docTextOf(declaration).contains(_subtypeSentence),
            docTextOf(declaration).contains(_closedSentence),
          )) {
            (true, false) => true,
            (false, true) => false,
            _ => null,
          },
    };
    expect(said, _sealedMayGrow);
  });
}
