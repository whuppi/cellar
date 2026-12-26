// Reads the interfaces an application implements from the sources of lib, and
// renders test/guards/interface_members.txt, the list of their members. Shared
// by the guard beside it and tool/interface_members.dart. It runs no test
// itself.
library;

import 'package:analyzer/dart/ast/ast.dart';

import 'api_surface.dart';

/// The committed list.
const String interfaceMembersFile = 'test/guards/interface_members.txt';

const _header = '''
# The members of every public interface an application implements: the name, a
# tab, and the member as declared. A change of a line is a major version (the
# guard beside this file says what to do instead). Written by
# `make interface-members`.
''';

/// Every interface that the public libraries export for an application to
/// implement.
List<ClassDeclaration> get publicInterfaces => [
  for (final declaration in publicDeclarations.values)
    if (declaration is ClassDeclaration &&
        declaration.abstractKeyword != null &&
        declaration.interfaceKeyword != null)
      declaration,
];

/// Every member of the public interfaces, one line each: the interface, a tab,
/// and the member as declared.
List<String> interfaceMembers() => [
  for (final declaration in publicInterfaces)
    for (final member in declaration.body.members)
      '${declaration.namePart.typeName.lexeme}\t${_signatureOf(member)}',
]..sort();

/// The whole file, as the sources say it should be.
String renderInterfaceMembers() =>
    '$_header\n${interfaceMembers().join('\n')}\n';

/// [member] without its doc comment, on one line.
String _signatureOf(ClassMember member) =>
    member.toSource().replaceAll(RegExp(r'\s+'), ' ');
