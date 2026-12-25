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
/// read by its default URI, relative to the entry's folder, and filtered by its
/// `show` and `hide` clauses. A name with a leading underscore is private.
List<ApiName> exportedNames(String entry) {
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
    for (final declaration in parsed('$dir/$uri').declarations) {
      for (final full in _publicNames(declaration)) {
        final owner = full.split('.').first.split('(').first;
        if (hasShow && !shown.contains(owner)) continue;
        if (hidden.contains(owner)) continue;
        names.add(ApiName(full, _identifierOf(full)));
      }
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
List<String> _publicNames(CompilationUnitMember declaration) {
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
