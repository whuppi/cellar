// vm-only: parses the seam and the layout names with package:analyzer.
@TestOn('vm')
library;

import 'dart:io';

import 'package:analyzer/dart/ast/ast.dart';
import 'package:test/test.dart';

import 'api_surface.dart';

/// The IndexedDB old-object seam: the contract frozen readers implement.
const _seamPath = 'lib/src/backends/indexed_db/format/old_objects.dart';
const _snapshotPath = 'tool/old_objects_seam.txt';
const _namesPath = 'lib/src/backends/indexed_db/layout/indexed_db_names.dart';

/// Current-layout words that belong only to the engine and the main path.
const _engineOnlyWords = ['partSize', 'putPart', 'newToken', 'currentRecord'];

String _norm(String text) => text
    .replaceAll(RegExp(r'\s+'), ' ')
    .replaceAll(' ,', ',')
    .replaceAll('( ', '(')
    .replaceAll(' )', ')')
    .trim();

/// The public classes and their public members in the seam, one line each.
List<String> _seamMembers() {
  final out = <String>[];
  for (final declaration in parsed(_seamPath).declarations) {
    if (declaration is! ClassDeclaration) continue;
    final className = declaration.namePart.typeName.lexeme;
    if (className.startsWith('_')) continue;
    out.add('class $className');
    final body = declaration.body;
    if (body is! BlockClassBody) continue;
    for (final member in body.members) {
      if (member is FieldDeclaration) {
        final type = _norm(member.fields.type?.toSource() ?? '');
        for (final variable in member.fields.variables) {
          final name = variable.name.lexeme;
          if (name.startsWith('_')) continue;
          out.add('$className.$name : $type');
        }
      } else if (member is ConstructorDeclaration) {
        final name = member.name?.lexeme ?? className;
        if (name.startsWith('_')) continue;
        final params = _norm(member.parameters.toSource());
        out.add('$className.$name($params)');
      } else if (member is MethodDeclaration) {
        final name = member.name.lexeme;
        if (name.startsWith('_')) continue;
        final ret = _norm(member.returnType?.toSource() ?? '');
        final params = member.parameters == null
            ? ''
            : _norm(member.parameters!.toSource());
        final kind = member.isGetter
            ? 'get'
            : (member.isSetter ? 'set' : 'method');
        out.add('$className.$name $kind $ret($params)');
      }
    }
  }
  out.sort();
  return out;
}

void main() {
  test('wall 9: the seam member list matches its locked snapshot, and a '
      'member may be added, never changed or removed', () {
    final snapshot = [
      for (final raw in File(_snapshotPath).readAsLinesSync())
        if (raw.trim().isNotEmpty && !raw.trim().startsWith('#')) raw.trim(),
    ]..sort();
    final current = _seamMembers();
    final currentSet = current.toSet();
    final snapshotSet = snapshot.toSet();
    final removed = [
      for (final line in snapshot)
        if (!currentSet.contains(line)) line,
    ];
    final added = [
      for (final line in current)
        if (!snapshotSet.contains(line)) line,
    ];
    expect(
      removed,
      isEmpty,
      reason:
          'a seam member changed or was removed; the seam is add-only:\n'
          '${removed.join('\n')}',
    );
    expect(
      added,
      isEmpty,
      reason:
          'a new seam member is not in $_snapshotPath; add it there:\n'
          '${added.join('\n')}',
    );
  });

  test('wall 10: the seam holds no current-layout literal or identifier and '
      'no current-only engine word', () {
    final names = File(_namesPath).readAsStringSync();
    final stringValues = [
      for (final match in RegExp(
        r"const\s+String\s+\w+\s*=\s*'([^']+)'\s*;",
      ).allMatches(names))
        match.group(1)!,
    ];
    final identifiers = [
      for (final match in RegExp(
        r'const\s+String\s+(\w+)\s*=',
      ).allMatches(names))
        match.group(1)!,
    ];
    expect(stringValues, isNotEmpty);
    expect(identifiers, isNotEmpty);
    final seam = File(_seamPath).readAsStringSync();
    final hits = <String>[];
    for (final value in stringValues) {
      if (seam.contains("'$value'") || seam.contains('"$value"')) {
        hits.add('literal "$value"');
      }
    }
    for (final identifier in identifiers) {
      if (RegExp('\\b${RegExp.escape(identifier)}\\b').hasMatch(seam)) {
        hits.add('identifier $identifier');
      }
    }
    for (final word in _engineOnlyWords) {
      if (RegExp('\\b${RegExp.escape(word)}\\b').hasMatch(seam)) {
        hits.add('current-layout word $word');
      }
    }
    expect(
      hits,
      isEmpty,
      reason: 'the seam must stay layout-free:\n${hits.join('\n')}',
    );
  });
}
