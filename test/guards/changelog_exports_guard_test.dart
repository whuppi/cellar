// The changelog entries since 1.0.0 cover the change in the public names. A name the
// 1.0.0 release exports and HEAD does not is named in backticks in a Breaking or
// Action bullet; a name HEAD exports and 1.0.0 did not is named in some bullet;
// a new subtype of a class that 1.0.0 sealed is named in backticks in a Breaking
// bullet. The 1.0.0 names are read from the release's source in the pub cache.
library;

import 'dart:io';

import 'package:analyzer/dart/ast/ast.dart';
import 'package:test/test.dart';

import '../../tool/compat/migration_samples.dart';
import 'api_surface.dart';

const _headLibraries = [
  'lib/cellar.dart',
  'lib/backend.dart',
  'lib/testing.dart',
];
const _releaseLibraries = [
  'lib/cellar.dart',
  'lib/cellar_lowlevel.dart',
  'lib/testing.dart',
];
const _changelog = 'CHANGELOG.pre.md';

/// The public names of the libraries that exist under [root]: the names they
/// declare and the members their classes inherit, without `@internal` ones.
Set<String> _publicNames(String root, List<String> entries) => {
  for (final entry in entries)
    if (File('$root/$entry').existsSync()) ...[
      for (final name in exportedNames('$root/$entry', includeInternal: false))
        name.full,
      for (final name in inheritedNames('$root/$entry', includeInternal: false))
        name,
    ],
};

/// The text of a name with its punctuation dropped, so `IndexedDbBackend(chunkSize:)`
/// and `IndexedDbBackend(chunkSize)` read alike.
String _plain(String name) => name.replaceAll(RegExp(r'[^\w.]'), '');

/// Members every class has by inheritance; a change to them is not a change to the API.
const _inherited = {
  'toString',
  'hashCode',
  '==',
  'runtimeType',
  'noSuchMethod',
};

/// The names that [from] has and [other] does not, without the names that follow
/// from a class that is itself in that set (its members, its parameters) and
/// without the inherited members.
Set<String> _changed(Set<String> from, Set<String> other) {
  final candidates = from.difference(other);
  final classes = {
    for (final n in candidates)
      if (!n.contains('.') && !n.contains('(')) n,
  };
  return {
    for (final n in candidates)
      if (!_inherited.contains(n.split('.').last) &&
          !(n.contains('.') && classes.contains(_ownerOf(n))) &&
          !(n.contains('(') &&
              candidates.contains(n.substring(0, n.indexOf('(')))))
        n,
  };
}

String _ownerOf(String name) => name.split(RegExp(r'[.(]')).first;

/// The entries of the pre-release changelog after 1.0.0, the open one and those a
/// tag has released: together they tell of every change since the release that the
/// names are compared with.
List<String> _entriesSinceRelease() {
  final lines = File(_changelog).readAsLinesSync();
  final start = lines.indexWhere((l) => l.startsWith('## '));
  final end = lines.indexWhere((l) => l.startsWith('## 1.0.0'), start + 1);
  return lines.sublist(start + 1, end < 0 ? lines.length : end);
}

/// The backticked spans of the Breaking and Action bullets of [entry], as plain text.
List<String> _actionSpans(List<String> entry) {
  final spans = <String>[];
  for (final line in entry) {
    if (!line.startsWith('- **Breaking:**') &&
        !line.startsWith('- **Action:**')) {
      continue;
    }
    for (final m in RegExp(r'`([^`]+)`').allMatches(line)) {
      spans.add(_plain(m.group(1)!));
    }
  }
  return spans;
}

/// The classes a tree of sources declares, with whether each is sealed and the
/// names of its direct supertypes.
Map<String, ({bool sealed, List<String> supers})> _classes(String root) {
  final out = <String, ({bool sealed, List<String> supers})>{};
  for (final unit in parsedTree('$root/lib').values) {
    for (final decl in unit.declarations.whereType<ClassDeclaration>()) {
      final supers = [
        if (decl.extendsClause != null)
          decl.extendsClause!.superclass.name.lexeme,
        for (final i
            in decl.implementsClause?.interfaces ?? const <NamedType>[])
          i.name.lexeme,
      ];
      out[decl.namePart.typeName.lexeme] = (
        sealed: decl.sealedKeyword != null,
        supers: supers,
      );
    }
  }
  return out;
}

void main() {
  final releaseRoot0 = releaseRoot();
  final release = _publicNames(releaseRoot0, _releaseLibraries);
  final head = _publicNames('.', _headLibraries);
  final entry = _entriesSinceRelease();
  final spans = _actionSpans(entry);
  final entryText = entry.join('\n');

  test(
    'a name 1.0.0 exports and HEAD does not is in a Breaking or Action bullet',
    () {
      final findings = <String>[];
      for (final name in _changed(release, head).toList()..sort()) {
        if (!spans.any((s) => s.contains(_plain(name)))) {
          findings.add(
            'removed $name: no backticked name in a Breaking or Action bullet',
          );
        }
      }
      expect(findings, isEmpty, reason: findings.join('\n'));
    },
  );

  test('a name HEAD exports and 1.0.0 did not is in some bullet since', () {
    final findings = <String>[];
    for (final name in _changed(head, release).toList()..sort()) {
      final word = RegExp('\\b${RegExp.escape(_identifierOf(name))}\\b');
      if (!word.hasMatch(entryText)) {
        findings.add('added $name: its identifier is in no bullet since 1.0.0');
      }
    }
    expect(findings, isEmpty, reason: findings.join('\n'));
  });

  test('a new subtype of a class 1.0.0 sealed is in a Breaking bullet', () {
    final releaseClasses = _classes(releaseRoot0);
    final headClasses = _classes('.');
    final sealed = {
      for (final e in releaseClasses.entries)
        if (e.value.sealed) e.key,
    };
    final findings = <String>[];
    for (final e in headClasses.entries) {
      if (release.contains(e.key) || !head.contains(e.key)) continue;
      if (!e.value.supers.any(sealed.contains)) continue;
      final breaking = [
        for (final line in entry)
          if (line.startsWith('- **Breaking:**')) line,
      ];
      final named = breaking.any(
        (line) => RegExp(r'`[^`]*\b' + e.key + r'\b[^`]*`').hasMatch(line),
      );
      if (!named) {
        findings.add(
          'new subtype ${e.key} of ${e.value.supers.join(', ')}: no Breaking bullet names it',
        );
      }
    }
    expect(findings, isEmpty, reason: findings.join('\n'));
  });
}

/// The identifier a public name is read by: the parameter in `Owner(param)`,
/// the member in `Owner.member`, the type in `Owner`.
String _identifierOf(String name) {
  final open = name.indexOf('(');
  if (open >= 0) {
    return name.substring(open + 1, name.length - 1).replaceAll(':', '');
  }
  return name.split('.').last;
}
