// vm-only: parses lib with package:analyzer.
@TestOn('vm')
/// No layer builds an `ObjectInfo` from another one field by field: a field that
/// is added later is then missing there, and nothing says so. A layer that
/// changes a field uses `copyWith`.
///
/// Two rules hold it. A constructor call of `ObjectInfo` or `UnboundObjectInfo`
/// stands only in the files listed here, which make one from a record or a
/// listed entry. And each `copyWith`, and the `==` of `ObjectInfo`, names every
/// field of its class.
library;

import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:test/test.dart';

const _home = 'lib/src/contract/object_info.dart';

/// The files that make an info from something that is no info, and how many
/// calls each has.
const _makers = {
  'lib/src/backends/file_system/store/object_pairs.dart': 2,
  'lib/src/backends/indexed_db/format/old_objects_engine.dart': 1,
  'lib/src/backends/indexed_db/store/object_rows.dart': 1,
  'lib/src/backends/part_store/store/part_records.dart': 1,
  'lib/src/cellar/storage_scope.dart': 1,
  'lib/src/decorators/chunked_upgrade/upgrade/old_side.dart': 1,
  'lib/src/testing/kit/list_all.dart': 1,
};

/// Counts the constructor calls of an info. An unresolved call without `const`
/// or `new` parses as a method call.
final class _Calls extends RecursiveAstVisitor<void> {
  int found = 0;

  static const _names = {'ObjectInfo', 'UnboundObjectInfo'};

  @override
  void visitMethodInvocation(MethodInvocation node) {
    if (node.target == null && _names.contains(node.methodName.name)) found++;
    super.visitMethodInvocation(node);
  }

  @override
  void visitInstanceCreationExpression(InstanceCreationExpression node) {
    if (_names.contains(node.constructorName.type.name.lexeme)) found++;
    super.visitInstanceCreationExpression(node);
  }
}

/// How many infos [source] constructs.
int _callsIn(String source) {
  final calls = _Calls();
  parseString(content: source).unit.accept(calls);
  return calls.found;
}

/// What [source], the file of the two classes, leaves out: a line for each
/// field that a `copyWith` does not pass on or that `==` does not compare.
List<String> _missingIn(String source) {
  final missing = <String>[];
  final inherited = <String>{};
  for (final type in parseString(
    content: source,
  ).unit.declarations.whereType<ClassDeclaration>()) {
    final owner = type.namePart.typeName.lexeme;
    final members = (type.body as BlockClassBody).members;
    final own = {
      for (final member in members.whereType<FieldDeclaration>())
        if (!member.isStatic)
          for (final field in member.fields.variables) field.name.lexeme,
    };
    final methods = {
      for (final member in members.whereType<MethodDeclaration>())
        member.name.lexeme: member.body.toSource(),
    };
    final copy = methods['copyWith'] ?? '';
    for (final field in {...inherited, ...own}) {
      if (!RegExp('[(, ]$field: ').hasMatch(copy)) {
        missing.add('$owner.copyWith: $field');
      }
    }
    if (inherited.isEmpty) {
      final equal = methods['=='] ?? '';
      for (final field in own) {
        if (!equal.contains('other.$field')) missing.add('$owner.==: $field');
      }
    }
    inherited.addAll(own);
  }
  return missing;
}

void main() {
  test('an info is made from another one with copyWith alone', () {
    final found = <String, int>{};
    for (final entity in Directory('lib').listSync(recursive: true)) {
      if (entity is! File || !entity.path.endsWith('.dart')) continue;
      final path = entity.path.replaceAll(r'\', '/');
      if (path == _home) continue;
      final calls = _callsIn(entity.readAsStringSync());
      if (calls > 0) found[path] = calls;
    }
    expect(
      found,
      _makers,
      reason:
          'a layer that changes a field of an info calls copyWith, which '
          'carries the others. A file that makes an info from a record is '
          'listed in this guard.',
    );
  });

  test('copyWith carries every field, and == compares every one', () {
    expect(_missingIn(File(_home).readAsStringSync()), isEmpty);
  });

  test('the guard sees a call, and a field that is left out', () {
    expect(_callsIn('final a = ObjectInfo(key: b.key);'), 1);
    expect(_callsIn('final a = const UnboundObjectInfo(key: "k");'), 1);
    expect(_callsIn('final a = b.copyWith(key: "k");'), 0);
    final source = File(_home).readAsStringSync();
    expect(_missingIn(source.replaceAll('seal: seal ?? this.seal,', '')), [
      'ObjectInfo.copyWith: seal',
      'UnboundObjectInfo.copyWith: seal',
    ]);
    expect(_missingIn(source.replaceAll('damaged: damaged,', '')), [
      'UnboundObjectInfo.copyWith: damaged',
    ]);
    expect(_missingIn(source.replaceAll('seal == other.seal &&', '')), [
      'ObjectInfo.==: seal',
    ]);
  });
}
