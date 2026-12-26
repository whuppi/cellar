// vm-only: reads the sources of lib with dart:io, and parses them.
@TestOn('vm')
library;

import 'dart:io';

import 'package:analyzer/dart/ast/ast.dart';
import 'package:test/test.dart';

import 'api_surface.dart';

/// What each public enum and each type with subtypes tells an application about a
/// later 2.x: whether it can grow. After a release the sentence is a promise, so a
/// change of one is a change of this file.
///
/// `sealed` promises that a `switch` naming every subtype is whole, and a new
/// subtype then fails the application's build. So a type that may grow is
/// `abstract final`, and a sealed one is closed.

const _valueSentence =
    'A minor version may add a value; switch with a default.';
const _subtypeSentence = 'A minor version may add a subtype';
const _closedSentence = 'Closed: no minor adds a subtype.';

/// The public types a minor version may add a subtype to.
const _mayGrow = {'CellarChange', 'Volume'};

/// The public sealed types.
const _closed = {'MaterializedObject', 'StoredBytesReport'};

/// The public classes for which [test] holds.
Set<String> _classesWhere(bool Function(ClassDeclaration declaration) test) => {
  for (final MapEntry(key: name, value: declaration)
      in publicDeclarations.entries)
    if (declaration is ClassDeclaration && test(declaration)) name,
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

  test('no type that a minor version may add a subtype to is sealed', () {
    final open = _classesWhere((d) => docTextOf(d).contains(_subtypeSentence));
    expect(open, _mayGrow);
    expect(
      open.intersection(_classesWhere((d) => d.sealedKeyword != null)),
      isEmpty,
      reason: 'make it `abstract final`: a new subtype must not break a build',
    );
  });

  test('every public sealed type says that it is closed', () {
    final sealed = _classesWhere((d) => d.sealedKeyword != null);
    expect(sealed, _closed);
    expect(
      _classesWhere((d) => docTextOf(d).contains(_closedSentence)),
      sealed,
    );
  });

  // The last branch an open type needs hides a subtype that nobody handled, so
  // the one place in lib that must name every subtype is held to it here.
  test('the scope gives its own key to every kind of Volume', () {
    final kinds = [
      for (final declaration in parsed(
        'lib/src/contract/volume.dart',
      ).declarations.whereType<ClassDeclaration>())
        if (declaration.extendsClause?.superclass.name.lexeme == 'Volume')
          declaration.namePart.typeName.lexeme,
    ];
    expect(kinds, isNotEmpty);
    final source = File('lib/src/cellar/scope_volumes.dart').readAsStringSync();
    expect(
      [
        for (final kind in kinds)
          if (!RegExp('$kind\\([^)]*\\) => $kind\\(').hasMatch(source)) kind,
      ],
      isEmpty,
      reason: 'volumeCreate has no branch for these',
    );
  });
}
