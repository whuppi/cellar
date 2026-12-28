// vm-only: reads the sources of lib with dart:io, and parses them.
@TestOn('vm')
library;

import 'dart:io';

import 'package:analyzer/dart/ast/ast.dart';
import 'package:test/test.dart';

import 'api_surface.dart';

/// The libraries whose exports are the public surface.
const _entries = ['lib/cellar.dart', 'lib/backend.dart', 'lib/testing.dart'];

/// The modifier each listed type must carry, from test/guards/api_modifiers.txt.
Map<String, String> _listed() {
  final out = <String, String>{};
  for (final line in File('test/guards/api_modifiers.txt').readAsLinesSync()) {
    if (line.isEmpty || line.startsWith('#')) continue;
    final cells = line.split('\t');
    out[cells[0]] = cells[1];
  }
  return out;
}

/// Whether an export directive brings [name]: its `show` and `hide` clauses.
bool _reaches(ExportDirective directive, String name) {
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
  if (hasShow && !shown.contains(name)) return false;
  return !hidden.contains(name);
}

/// Adds to [out] every file that declares [name] and that [file] exports it
/// from, following each export down to its declaring file. A conditional export
/// names one file per platform, and both are followed.
void _collectProviders(
  String file,
  String name,
  List<String> out,
  Set<String> seen,
) {
  if (!seen.add(file)) return;
  if (_declaredIn(file, name) != null && !out.contains(file)) out.add(file);
  final dir = file.substring(0, file.lastIndexOf('/'));
  for (final directive in parsed(
    file,
  ).directives.whereType<ExportDirective>()) {
    if (!_reaches(directive, name)) continue;
    final uris = [
      directive.uri.stringValue!,
      for (final c in directive.configurations) c.uri.stringValue!,
    ];
    for (final uri in uris) {
      _collectProviders('$dir/$uri', name, out, seen);
    }
  }
}

/// The name a top-level declaration introduces, or null.
String? _nameOf(CompilationUnitMember declaration) => switch (declaration) {
  ClassDeclaration() => declaration.namePart.typeName.lexeme,
  EnumDeclaration() => declaration.namePart.typeName.lexeme,
  MixinDeclaration() => declaration.name.lexeme,
  GenericTypeAlias() => declaration.name.lexeme,
  _ => null,
};

/// The modifiers a declaration carries, in Dart's order, space-separated; empty
/// for a plain class.
String _modifiersOf(CompilationUnitMember declaration) => switch (declaration) {
  ClassDeclaration() => [
    if (declaration.abstractKeyword != null) 'abstract',
    if (declaration.baseKeyword != null) 'base',
    if (declaration.finalKeyword != null) 'final',
    if (declaration.interfaceKeyword != null) 'interface',
    if (declaration.sealedKeyword != null) 'sealed',
    if (declaration.mixinKeyword != null) 'mixin',
  ].join(' '),
  EnumDeclaration() => 'enum',
  MixinDeclaration() => 'mixin declaration',
  GenericTypeAlias() => 'typedef',
  _ => declaration.runtimeType.toString(),
};

/// Every declaration of a listed type that differs from its listed modifier, as
/// one line each, in list order. A listed type no export reaches is one line.
///
/// A file is a provider of a name when an export that reaches the name declares
/// it: a wholesale export of a file that does not declare the name is no
/// provider. Both platform files of a conditional export are providers.
List<String> modifierMismatches() {
  final out = <String>[];
  for (final entry in _listed().entries) {
    final name = entry.key;
    final want = entry.value;
    final providers = <String>[];
    for (final lib in _entries) {
      _collectProviders(lib, name, providers, <String>{});
    }
    if (providers.isEmpty) {
      out.add('$name: not exported from ${_entries.join(', ')}');
      continue;
    }
    for (final path in providers) {
      final found = _declaredIn(path, name)!;
      if (found != want) {
        final shown = found.isEmpty ? 'no modifier' : '"$found"';
        out.add('$name in $path: $shown (must be "$want")');
      }
    }
  }
  return out;
}

/// The modifiers of the top-level declaration [name] in [path], or null when
/// the file declares no such name.
String? _declaredIn(String path, String name) {
  for (final declaration in parsed(path).declarations) {
    if (_nameOf(declaration) == name) return _modifiersOf(declaration);
  }
  return null;
}

void main() {
  test('every listed type carries the modifier it must have at the tag', () {
    expect(
      modifierMismatches(),
      isEmpty,
      reason:
          'the modifiers that differ from test/guards/api_modifiers.txt, one '
          'per line',
    );
  });
}
