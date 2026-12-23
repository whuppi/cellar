// The members of one class, and what each one touches: the members of the
// same class it reads or calls, and the fields it writes. A method body names
// a member by a bare name or as `this.name`; a local of the same name shadows
// it. With a map of member to part (a tsv: member, tab, part), the edges that
// cross parts are listed after the graph.
//
//   dart run tool/member_graph.dart <file.dart> <ClassName> [map.tsv]
//
// It reads syntax, not types: a name that a body uses as another object's
// member is not counted, and a closure's own locals are not seen as shadows.
import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';

/// The graph of one class: each member's reads and writes, by member name.
/// Writes are a subset of reads, since an assignment names its target too.
final class MemberGraph {
  const MemberGraph(this.reads, this.writes);

  /// Member → the members of the class it reads or calls.
  final Map<String, Set<String>> reads;

  /// Member → the fields it writes.
  final Map<String, Set<String>> writes;
}

/// The graph of the class [className] in [source].
MemberGraph memberGraph(String source, String className) {
  final unit = parseString(content: source, throwIfDiagnostics: false).unit;
  final classes = unit.declarations
      .whereType<ClassDeclaration>()
      .where((c) => c.namePart.typeName.lexeme == className)
      .toList();
  if (classes.length != 1) {
    throw ArgumentError('$className: expected one class of that name');
  }
  final members = classes.single.body.members;
  final bodies = <String, List<AstNode>>{};
  final fields = <String>{};
  final names = <String>{};
  void member(String name, AstNode node) {
    names.add(name);
    bodies.putIfAbsent(name, () => []).add(node);
  }

  for (final m in members) {
    if (m is MethodDeclaration) {
      member(m.name.lexeme, m);
    } else if (m is FieldDeclaration) {
      for (final v in m.fields.variables) {
        fields.add(v.name.lexeme);
        member(v.name.lexeme, v);
      }
    } else if (m is ConstructorDeclaration) {
      final named = m.name?.lexeme;
      final key = named == null ? className : '$className.$named';
      bodies.putIfAbsent(key, () => []).add(m);
    }
  }

  final reads = <String, Set<String>>{};
  final writes = <String, Set<String>>{};
  for (final entry in bodies.entries) {
    final locals = _Locals();
    for (final node in entry.value) {
      node.accept(locals);
    }
    final scan = _Refs(names, fields, locals.names);
    for (final node in entry.value) {
      node.accept(scan);
    }
    reads[entry.key] = scan.reads;
    writes[entry.key] = scan.writes;
  }
  return MemberGraph(reads, writes);
}

/// The names a member declares for itself: its parameters and its locals.
final class _Locals extends RecursiveAstVisitor<void> {
  final Set<String> names = {};

  @override
  void visitVariableDeclaration(VariableDeclaration node) {
    names.add(node.name.lexeme);
    super.visitVariableDeclaration(node);
  }

  @override
  void visitFormalParameterList(FormalParameterList node) {
    for (final parameter in node.parameters) {
      final name = parameter.name;
      if (name != null) names.add(name.lexeme);
    }
    super.visitFormalParameterList(node);
  }
}

/// The member references and field writes in one member's nodes.
final class _Refs extends RecursiveAstVisitor<void> {
  _Refs(this.members, this.fields, this.locals);

  final Set<String> members;
  final Set<String> fields;
  final Set<String> locals;
  final Set<String> reads = {};
  final Set<String> writes = {};

  void _read(String name) {
    if (members.contains(name) && !locals.contains(name)) reads.add(name);
  }

  void _write(Expression target) {
    final name = switch (target) {
      SimpleIdentifier() => target.name,
      PropertyAccess() when target.target is ThisExpression =>
        target.propertyName.name,
      _ => null,
    };
    if (name != null && fields.contains(name) && !locals.contains(name)) {
      writes.add(name);
    }
  }

  @override
  void visitPropertyAccess(PropertyAccess node) {
    if (node.target is ThisExpression) _read(node.propertyName.name);
    super.visitPropertyAccess(node);
  }

  @override
  void visitSimpleIdentifier(SimpleIdentifier node) {
    final parent = node.parent;
    final isMemberOfOther =
        (parent is PropertyAccess && parent.propertyName == node) ||
        (parent is PrefixedIdentifier && parent.identifier == node) ||
        (parent is MethodInvocation &&
            parent.methodName == node &&
            parent.target != null);
    final isDeclared =
        parent is VariableDeclaration && parent.name == node.token;
    if (!isMemberOfOther && !isDeclared && parent is! Label) {
      _read(node.name);
    }
    super.visitSimpleIdentifier(node);
  }

  @override
  void visitAssignmentExpression(AssignmentExpression node) {
    _write(node.leftHandSide);
    super.visitAssignmentExpression(node);
  }

  @override
  void visitPrefixExpression(PrefixExpression node) {
    if (node.operator.lexeme == '++' || node.operator.lexeme == '--') {
      _write(node.operand);
    }
    super.visitPrefixExpression(node);
  }

  @override
  void visitPostfixExpression(PostfixExpression node) {
    if (node.operator.lexeme == '++' || node.operator.lexeme == '--') {
      _write(node.operand);
    }
    super.visitPostfixExpression(node);
  }
}

String _list(Set<String> names) =>
    names.isEmpty ? '-' : (names.toList()..sort()).join(', ');

/// One line per member: `member reads … writes …`, sorted by member.
String formatGraph(MemberGraph graph) {
  final buf = StringBuffer();
  for (final member in graph.reads.keys.toList()..sort()) {
    buf.writeln(
      '$member reads ${_list(graph.reads[member]!)} '
      'writes ${_list(graph.writes[member]!)}',
    );
  }
  return buf.toString();
}

/// The member → part map of [tsv]: one `member<TAB>part` row each.
Map<String, String> parsePartMap(String tsv) {
  final parts = <String, String>{};
  for (final raw in tsv.split('\n')) {
    final line = raw.trim();
    if (line.isEmpty) continue;
    final cols = line.split('\t');
    if (cols.length != 2) throw FormatException('bad map row: $raw');
    parts[cols[0]] = cols[1];
  }
  return parts;
}

/// Each read that crosses from one part to another, as
/// `member (part) -> other (part)`.
List<String> crossingEdges(MemberGraph graph, Map<String, String> part) {
  final out = <String>[];
  for (final member in graph.reads.keys.toList()..sort()) {
    for (final other in graph.reads[member]!.toList()..sort()) {
      final from = part[member];
      final to = part[other];
      if (from != null && to != null && from != to) {
        out.add('$member ($from) -> $other ($to)');
      }
    }
  }
  return out;
}

void main(List<String> args) {
  if (args.length < 2 || args.length > 3) {
    stderr.writeln(
      'usage: dart run tool/member_graph.dart <file.dart> <ClassName> [map.tsv]',
    );
    exitCode = 64;
    return;
  }
  final graph = memberGraph(File(args[0]).readAsStringSync(), args[1]);
  stdout.write(formatGraph(graph));
  if (args.length == 3) {
    final part = parsePartMap(File(args[2]).readAsStringSync());
    for (final edge in crossingEdges(graph, part)) {
      stdout.writeln('CROSS $edge');
    }
  }
}
