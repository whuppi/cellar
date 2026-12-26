// vm-only: parses the sources of lib with package:analyzer, through api_surface.
@TestOn('vm')
library;

import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:test/test.dart';

import 'api_surface.dart';

/// A class or mixin declaration under lib/src, with the file that holds it.
class _Declaration {
  _Declaration(this.path, this.node);

  final String path;
  final CompilationUnitMember node;
}

/// Every class and mixin declared under lib/src, by name. A name declared in
/// more than one file (a native and a web twin) keeps each declaration.
Map<String, List<_Declaration>> _declarations() {
  final out = <String, List<_Declaration>>{};
  for (final entry in parsedTree('lib/src').entries) {
    for (final declaration in entry.value.declarations) {
      final name = switch (declaration) {
        ClassDeclaration() => declaration.namePart.typeName.lexeme,
        MixinDeclaration() => declaration.name.lexeme,
        _ => null,
      };
      if (name != null) {
        out
            .putIfAbsent(name, () => [])
            .add(_Declaration(entry.key, declaration));
      }
    }
  }
  return out;
}

/// Every identifier named in each file under `lib/`, by path.
final Map<String, Set<String>> _libIdentifiers = () {
  final out = <String, Set<String>>{};
  for (final entry in parsedTree('lib').entries) {
    final names = <String>{};
    entry.value.accept(_IdentifierNames(names));
    out[entry.key] = names;
  }
  return out;
}();

class _IdentifierNames extends RecursiveAstVisitor<void> {
  _IdentifierNames(this.names);

  final Set<String> names;

  @override
  void visitSimpleIdentifier(SimpleIdentifier node) {
    names.add(node.name);
    super.visitSimpleIdentifier(node);
  }
}

/// Whether a file under `lib/` other than [path] names [member].
bool _referencedOutside(String path, String member) => _libIdentifiers.entries
    .any((entry) => entry.key != path && entry.value.contains(member));

/// The public methods a class or mixin declares, setters included. A method
/// annotated `@internal` is package-internal and not public API only when a
/// file under `lib/` other than its own references it; one that only tests
/// use is refused, since tests go through a seam function. Getters and fields
/// are not read: a getter is never a duty a caller must remember, only a
/// method is.
List<String> _ownMethods(_Declaration declaration) {
  final members = switch (declaration.node) {
    ClassDeclaration(:final body) => _block(body),
    MixinDeclaration(:final body) => _block(body),
    _ => const <ClassMember>[],
  };
  return [
    for (final member in members)
      if (member is MethodDeclaration &&
          !member.isStatic &&
          !member.isGetter &&
          !member.name.lexeme.startsWith('_') &&
          !(member.metadata.any((a) => a.name.name == 'internal') &&
              _referencedOutside(declaration.path, member.name.lexeme)))
        member.name.lexeme,
  ];
}

List<ClassMember> _block(ClassBody body) =>
    body is BlockClassBody ? body.members.toList() : const [];

/// The interfaces a class implements, and the mixins it applies.
List<String> _implementsAndMixins(_Declaration declaration) {
  final node = declaration.node;
  if (node is! ClassDeclaration) return const [];
  return [
    for (final t in node.implementsClause?.interfaces ?? const <NamedType>[])
      t.name.lexeme,
    for (final t in node.withClause?.mixinTypes ?? const <NamedType>[])
      t.name.lexeme,
  ];
}

/// The superclass a class extends, if any.
String? _superclass(_Declaration declaration) => switch (declaration.node) {
  ClassDeclaration(:final extendsClause) =>
    extendsClause?.superclass.name.lexeme,
  _ => null,
};

/// The public methods a backend class offers in contracts: those of StorageBackend
/// and of every interface and mixin reached from the class, its superclasses
/// included, transitively. A superclass's own methods are not a contract, since
/// a superclass is an implementation.
Set<String> _contractMethods(
  String backend,
  Map<String, List<_Declaration>> decls,
) {
  final allowed = <String>{};
  final visited = <String>{};
  final queue = <String>['StorageBackend'];
  for (var name = backend; ;) {
    final declarations = decls[name] ?? const <_Declaration>[];
    for (final declaration in declarations) {
      queue.addAll(_implementsAndMixins(declaration));
    }
    final parent = declarations
        .map(_superclass)
        .whereType<String>()
        .firstOrNull;
    if (parent == null) break;
    name = parent;
  }
  while (queue.isNotEmpty) {
    final name = queue.removeLast();
    if (!visited.add(name)) continue;
    for (final declaration in decls[name] ?? const <_Declaration>[]) {
      final node = declaration.node;
      final interface = node is ClassDeclaration
          ? node.interfaceKeyword != null
          : false;
      if (interface || node is MixinDeclaration) {
        allowed.addAll(_ownMethods(declaration));
      }
      queue.addAll(_implementsAndMixins(declaration));
    }
  }
  return allowed;
}

/// The backend classes the low-level library exports: the shown names that end
/// in `Backend`, other than the StorageBackend interface.
List<String> _exportedBackends(Map<String, List<_Declaration>> decls) {
  final names = <String>{};
  for (final directive in parsed(
    'lib/backend.dart',
  ).directives.whereType<ExportDirective>()) {
    for (final combinator in directive.combinators) {
      if (combinator is! ShowCombinator) continue;
      for (final shown in combinator.shownNames) {
        final id = shown.name;
        if (id.endsWith('Backend') &&
            id != 'StorageBackend' &&
            decls.containsKey(id)) {
          names.add(id);
        }
      }
    }
  }
  return names.toList()..sort();
}

/// The public methods of an exported backend class that no contract it offers
/// names, as `Class.method`. A method is a duty a caller must remember to call,
/// and that is the one shape the contract refuses. Getters and fields are out
/// of this wall by rule, since a getter is never a duty.
List<String> contractBreaks() {
  final decls = _declarations();
  final hits = <String>[];
  for (final backend in _exportedBackends(decls)) {
    final allowed = _contractMethods(backend, decls);
    for (final declaration in decls[backend]!) {
      for (final method in _ownMethods(declaration)) {
        if (!allowed.contains(method)) hits.add('$backend.$method');
      }
    }
  }
  return hits.toSet().toList();
}

void main() {
  test('a backend class has no public method outside its contracts', () {
    final found = contractBreaks();
    expect(
      found,
      _expected,
      reason:
          'the contract breaks must be exactly the expected list, which stage 2 '
          'and stage 3 empty:\n${found.join('\n')}',
    );
  });

  test('what the dispose mixin gives a backend for its own use is protected, '
      'since the mixin puts it on every backend an application holds', () {
    final guard = _declarations()['DisposeGuard']!.single;
    final open = [
      for (final member in _block((guard.node as MixinDeclaration).body))
        if (member is MethodDeclaration &&
            !member.isGetter &&
            !member.metadata.any((a) => a.name.name == 'protected'))
          member.name.lexeme,
    ];
    expect(open, isEmpty);
  });

  test(
    'no exported backend class is a capability itself: what a backend can '
    'do is read from its capabilities value, which can say that it cannot',
    () {
      final decls = _declarations();
      final capabilities = _capabilityInterfaces(decls);
      expect(capabilities, containsAll(['ObjectMover', 'AgeStamper']));
      final claims = {
        for (final backend in _exportedBackends(decls))
          for (final declaration in decls[backend]!)
            for (final interface in _interfacesOf(declaration, decls))
              if (capabilities.contains(interface))
                '${declaration.path}: $backend implements $interface',
      };
      expect(claims, isEmpty, reason: claims.join('\n'));
    },
  );
}

/// The interfaces the fields of `BackendCapabilities` are typed with, and every
/// interface in lib/src that extends one.
Set<String> _capabilityInterfaces(Map<String, List<_Declaration>> decls) {
  final value = decls['BackendCapabilities']!.single.node as ClassDeclaration;
  final out = {
    for (final member in _block(value.body))
      if (member is FieldDeclaration)
        if (member.fields.type case final NamedType type)
          if (type.name.lexeme != 'bool') type.name.lexeme,
  };
  for (var before = 0; before != out.length;) {
    before = out.length;
    for (final MapEntry(key: name, value: found) in decls.entries) {
      for (final declaration in found) {
        final node = declaration.node;
        if (node is! ClassDeclaration || node.interfaceKeyword == null) {
          continue;
        }
        if (_implementsAndMixins(declaration).any(out.contains)) {
          out.add(name);
        }
      }
    }
  }
  return out;
}

/// Every interface and mixin [declaration] has, through its superclasses too.
Set<String> _interfacesOf(
  _Declaration declaration,
  Map<String, List<_Declaration>> decls,
) {
  final out = <String>{};
  final queue = [
    ..._implementsAndMixins(declaration),
    ?_superclass(declaration),
  ];
  while (queue.isNotEmpty) {
    final name = queue.removeLast();
    if (!out.add(name)) continue;
    for (final next in decls[name] ?? const <_Declaration>[]) {
      queue.addAll([..._implementsAndMixins(next), ?_superclass(next)]);
    }
  }
  return out;
}

/// The breaks the tree has today. A line is removed when its method leaves the
/// public surface; a line is never added here.
const _expected = <String>[];
