// vm-only: reads the sources of lib with dart:io, and parses them.
@TestOn('vm')
library;

import 'dart:io';

import 'package:analyzer/dart/ast/ast.dart';
import 'package:test/test.dart';

import 'api_surface.dart';

/// An application implements these interfaces, so no 2.x release adds to one:
/// each says so, and its members are held to test/guards/interface_members.txt.

const _frozenSentence =
    'No 2.x release adds a member or a parameter here. A new ability is a new '
    'capability, or a second interface that extends this one.';

const _membersFile = 'test/guards/interface_members.txt';

List<ClassDeclaration> get _interfaces => [
  for (final declaration in publicDeclarations.values)
    if (declaration is ClassDeclaration &&
        declaration.abstractKeyword != null &&
        declaration.interfaceKeyword != null)
      declaration,
];

/// Every member of the public interfaces, one line each: the interface, a tab,
/// and the member as declared.
List<String> _members() => [
  for (final declaration in _interfaces)
    for (final member in declaration.body.members)
      '${declaration.namePart.typeName.lexeme}\t${_signatureOf(member)}',
]..sort();

/// [member] without its doc comment, on one line.
String _signatureOf(ClassMember member) {
  final source = member.toSource();
  return source.replaceAll(RegExp(r'\s+'), ' ');
}

void main() {
  test('every public interface says that no 2.x release adds to it', () {
    final silent = [
      for (final declaration in _interfaces)
        if (!docTextOf(declaration).contains(_frozenSentence))
          declaration.namePart.typeName.lexeme,
    ];
    expect(silent, isEmpty, reason: 'the doc of each needs: $_frozenSentence');
    expect(_interfaces, isNotEmpty);
  });

  test('the members of every public interface are the listed ones', () {
    expect(
      _members(),
      [
        for (final line in File(_membersFile).readAsLinesSync())
          if (line.isNotEmpty && !line.startsWith('#')) line,
      ],
      reason:
          'an application implements these interfaces, so a change of a member '
          'or a parameter is a major version. A new ability is a new '
          'capability, or a second interface that extends the first '
          '(docs/UPDATING.md, S3c).',
    );
  });
}
