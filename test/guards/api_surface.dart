// Reads the public surface of a library from its parsed sources. A guard
// test imports it; it runs no test itself.
library;

import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';

/// One public name of a library: [full] is how a list names it (`Cellar.atPath`,
/// `Volumes.create(form)`, `Cellar`), and [identifier] is the identifier the
/// name is read by, which [splitWords] splits.
class ApiName {
  ApiName(this.full, this.identifier);

  final String full;
  final String identifier;
}

/// Splits an identifier into lower-case words: `excludeFromBackup` gives
/// `exclude`, `from` and `backup`, `iOS` gives `i` and `os`.
List<String> splitWords(String identifier) {
  final words = <String>[];
  for (final part in identifier.split('_').where((p) => p.isNotEmpty)) {
    for (final m in _wordPattern.allMatches(part)) {
      words.add(m.group(0)!.toLowerCase());
    }
  }
  return words;
}

final _wordPattern = RegExp(r'[A-Z]+(?![a-z])|[A-Z]?[a-z]+|\d+');

final Map<String, CompilationUnit> _units = {};

/// The parsed file at [path], read once per run.
CompilationUnit parsed(String path) => _units.putIfAbsent(
  path,
  () => parseString(
    content: File(path).readAsStringSync(),
    path: path,
    throwIfDiagnostics: false,
  ).unit,
);

/// Every `.dart` file under [root], parsed, as `path -> unit`, in path order.
Map<String, CompilationUnit> parsedTree(String root) {
  final paths =
      Directory(root)
          .listSync(recursive: true)
          .whereType<File>()
          .map((f) => f.path.replaceAll(r'\', '/'))
          .where((p) => p.endsWith('.dart'))
          .toList()
        ..sort();
  return {for (final path in paths) path: parsed(path)};
}

/// The public names a library entry file exports. Each export directive is
/// read by its default URI, relative to the folder of the file it is in, followed
/// through a file that exports again, and filtered by its `show` and `hide`
/// clauses. A name with a leading underscore is private.
List<ApiName> exportedNames(String entry, {bool includeInternal = true}) {
  final dir = entry.substring(0, entry.lastIndexOf('/'));
  final names = <ApiName>[];
  for (final directive in parsed(
    entry,
  ).directives.whereType<ExportDirective>()) {
    final uri = directive.uri.stringValue!;
    final shown = <String>{};
    final hidden = <String>{};
    var hasShow = false;
    for (final combinator in directive.combinators) {
      if (combinator is ShowCombinator) {
        hasShow = true;
        shown.addAll(combinator.shownNames.map((n) => n.name));
      } else if (combinator is HideCombinator) {
        hidden.addAll(combinator.hiddenNames.map((n) => n.name));
      }
    }
    final file = '$dir/$uri';
    for (final name in [
      for (final declaration in parsed(file).declarations)
        for (final full in _publicNames(declaration, includeInternal))
          ApiName(full, _identifierOf(full)),
      // A file that only exports: the switch between two platforms' classes.
      ...exportedNames(file, includeInternal: includeInternal),
    ]) {
      final owner = name.full.split('.').first.split('(').first;
      if (hasShow && !shown.contains(owner)) continue;
      if (hidden.contains(owner)) continue;
      names.add(name);
    }
  }
  return names;
}

/// The identifier a public name is read by: the parameter in `Owner.m(p)`,
/// the member in `Owner.m`, the type in `Owner`.
String _identifierOf(String full) {
  final open = full.indexOf('(');
  if (open >= 0) return full.substring(open + 1, full.length - 1);
  return full.split('.').last;
}

/// The public names one top-level declaration brings, as `Owner`,
/// `Owner.member` and `Owner.member(param)`. A top-level function or variable
/// is its own name.
List<String> _publicNames(
  CompilationUnitMember declaration,
  bool includeInternal,
) {
  if (!includeInternal && _isInternal(declaration.metadata)) return const [];
  final out = <String>[];
  if (declaration is FunctionDeclaration) {
    final name = declaration.name.lexeme;
    if (!name.startsWith('_')) out.add(name);
    return out;
  }
  if (declaration is TopLevelVariableDeclaration) {
    for (final v in declaration.variables.variables) {
      final name = v.name.lexeme;
      if (!name.startsWith('_')) out.add(name);
    }
    return out;
  }
  final owner = _ownerName(declaration);
  if (owner == null || owner.startsWith('_')) return out;
  out.add(owner);
  if (declaration is EnumDeclaration) {
    for (final constant in declaration.body.constants) {
      final name = constant.name.lexeme;
      if (!name.startsWith('_')) out.add('$owner.$name');
    }
  }
  for (final member in _members(declaration)) {
    if (!includeInternal && _isInternal(member.metadata)) continue;
    if (member is ConstructorDeclaration) {
      final name = member.name?.lexeme;
      if (name != null && name.startsWith('_')) continue;
      final full = name == null ? owner : '$owner.$name';
      out.add(full);
      out.addAll(_parameterNames(full, member.parameters.parameters));
    } else if (member is MethodDeclaration) {
      final name = member.name.lexeme;
      if (name.startsWith('_')) continue;
      final full = '$owner.$name';
      out.add(full);
      final params = member.parameters;
      if (params != null) {
        out.addAll(_parameterNames(full, params.parameters));
      }
    } else if (member is FieldDeclaration) {
      for (final v in member.fields.variables) {
        final name = v.name.lexeme;
        if (!name.startsWith('_')) out.add('$owner.$name');
      }
    }
  }
  return out;
}

String? _ownerName(CompilationUnitMember declaration) => switch (declaration) {
  ClassDeclaration() => declaration.namePart.typeName.lexeme,
  MixinDeclaration() => declaration.name.lexeme,
  EnumDeclaration() => declaration.namePart.typeName.lexeme,
  _ => null,
};

List<ClassMember> _members(CompilationUnitMember declaration) =>
    switch (declaration) {
      ClassDeclaration() => _blockMembers(declaration.body),
      MixinDeclaration() => _blockMembers(declaration.body),
      EnumDeclaration() => declaration.body.members.toList(),
      _ => const [],
    };

List<ClassMember> _blockMembers(ClassBody body) =>
    body is BlockClassBody ? body.members.toList() : const [];

/// The public parameters of one member, as `member(param)`.
List<String> _parameterNames(String member, NodeList<FormalParameter> params) {
  final out = <String>[];
  for (final p in params) {
    final name = _parameterName(p);
    if (name == null || name.startsWith('_')) continue;
    out.add('$member($name)');
  }
  return out;
}

/// A named field formal `{this._x}` is the public parameter `x`; a positional one
/// has no public name and keeps its private name, which the caller drops.
String? _parameterName(FormalParameter p) => switch (p) {
  FieldFormalParameter() when p.isNamed && p.name.lexeme.startsWith('_') =>
    p.name.lexeme.substring(1),
  FieldFormalParameter() => p.name.lexeme,
  SuperFormalParameter() => p.name.lexeme,
  RegularFormalParameter() => p.name?.lexeme,
};

/// Whether a declaration is annotated `@internal` (package:meta), with or without
/// its `meta.` prefix: it is not public surface for a user.
bool _isInternal(NodeList<Annotation> metadata) =>
    metadata.any((a) => a.name.name.split('.').last == 'internal');

/// The public members a class the entry exports inherits from its supertypes in
/// the same tree, as `Owner.member` and `Owner.member(param)`, without the members it declares itself. A
/// supertype outside the tree contributes nothing. With [includeInternal] false,
/// `@internal` members of the supertypes are left out.
List<String> inheritedNames(String entry, {bool includeInternal = true}) {
  final dir = entry.substring(0, entry.lastIndexOf('/'));
  final classes = <String, ClassDeclaration>{};
  for (final unit in parsedTree(dir).values) {
    for (final decl in unit.declarations.whereType<ClassDeclaration>()) {
      classes[decl.namePart.typeName.lexeme] = decl;
    }
  }
  final exported = {
    for (final name in exportedNames(entry, includeInternal: includeInternal))
      name.full,
  };
  final owners = {
    for (final name in exported) name.split(RegExp(r'[.(]')).first,
  };
  final out = <String>[];
  for (final owner in owners) {
    final decl = classes[owner];
    if (decl == null) continue;
    final inherited = _inheritedMemberNames(decl, classes, includeInternal, {
      owner,
    });
    // Two platforms can declare a class of one name, so what it declares itself
    // is what the entry exports of it.
    for (final member in inherited.toList()..sort()) {
      if (exported.contains('$owner.${member.split('(').first}')) continue;
      out.add('$owner.$member');
    }
  }
  return out;
}

/// The public methods, getters, setters and fields a class declares itself, as
/// `member` and `member(param)`. A static one is no member of a subclass.
Set<String> _memberNames(ClassDeclaration decl, bool includeInternal) {
  final out = <String>{};
  final body = decl.body;
  if (body is! BlockClassBody) return out;
  for (final member in body.members) {
    if (!includeInternal && _isInternal(member.metadata)) continue;
    if (member is MethodDeclaration && !member.name.lexeme.startsWith('_')) {
      if (member.isStatic) continue;
      final name = member.name.lexeme;
      out.add(name);
      if (member.parameters case final params?) {
        out.addAll(_parameterNames(name, params.parameters));
      }
    } else if (member is FieldDeclaration && !member.isStatic) {
      for (final v in member.fields.variables) {
        if (!v.name.lexeme.startsWith('_')) out.add(v.name.lexeme);
      }
    }
  }
  return out;
}

/// The member names a class inherits from its supertypes, transitively, within
/// [classes]. [seen] holds the classes already visited, so a cycle ends.
Set<String> _inheritedMemberNames(
  ClassDeclaration decl,
  Map<String, ClassDeclaration> classes,
  bool includeInternal,
  Set<String> seen,
) {
  final out = <String>{};
  for (final name in _supertypeNames(decl)) {
    final sup = classes[name];
    if (sup == null || !seen.add(name)) continue;
    out.addAll(_memberNames(sup, includeInternal));
    out.addAll(_inheritedMemberNames(sup, classes, includeInternal, seen));
  }
  return out;
}

/// The names of a class's direct supertypes: its superclass and its interfaces.
List<String> _supertypeNames(ClassDeclaration decl) => [
  if (decl.extendsClause != null) decl.extendsClause!.superclass.name.lexeme,
  for (final i in decl.implementsClause?.interfaces ?? const <NamedType>[])
    i.name.lexeme,
];

/// The libraries whose exports are the public surface.
const libraryEntries = [
  'lib/cellar.dart',
  'lib/backend.dart',
  'lib/testing.dart',
];

/// The public declarations of the library entries, by name.
final Map<String, CompilationUnitMember> publicDeclarations = () {
  final names = {
    for (final entry in libraryEntries)
      for (final name in exportedNames(entry)) name.full,
  };
  final found = <String, CompilationUnitMember>{};
  for (final unit in parsedTree('lib').values) {
    for (final declaration in unit.declarations) {
      final name = switch (declaration) {
        ClassDeclaration() => declaration.namePart.typeName.lexeme,
        EnumDeclaration() => declaration.namePart.typeName.lexeme,
        _ => null,
      };
      if (name != null && names.contains(name)) found[name] = declaration;
    }
  }
  return found;
}();

/// The doc comment of [node] as one line of text.
String docTextOf(AnnotatedNode node) => [
  for (final token in node.documentationComment?.tokens ?? const [])
    '$token'.replaceFirst(RegExp('^/// ?'), ''),
].join(' ').replaceAll(RegExp(r'\s+'), ' ');
