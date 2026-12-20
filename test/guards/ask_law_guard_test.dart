// vm-only: parses the facade's sources with package:analyzer, through api_surface.
@TestOn('vm')
library;

import 'dart:io';

import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:test/test.dart';

import 'api_surface.dart';

/// The files that hold `ask:` tests. The native file needs a real folder, so it
/// cannot be in the battery that every runner imports; both are read here.
const _askTestFiles = [
  'test/batteries/ask_law_battery.dart',
  'test/platform/native/ask_law_battery.dart',
];

/// The name of a formal parameter, or null for one without a name. A field
/// parameter `this._x` is called `x` by its callers: the underscore marks the
/// field, not the parameter.
String? _paramName(FormalParameter p) => switch (p) {
  FieldFormalParameter() => p.name.lexeme.replaceFirst(RegExp(r'^_'), ''),
  SuperFormalParameter() => p.name.lexeme,
  RegularFormalParameter() => p.name?.lexeme,
};

/// The classes a caller builds: the parameters of their public constructors
/// are asks.
const _builtByCaller = {'Cellar'};

/// The classes whose public methods a caller calls: the parameters of those
/// methods are asks. `Volumes` is handed out by `Cellar.volumes`, so its
/// constructor, which cellar calls, is not an ask.
const _calledByCaller = {'Cellar', 'Volumes'};

/// The class names a type annotation refers to, its type arguments included.
Iterable<String> _namedTypes(TypeAnnotation? type) sync* {
  if (type is! NamedType) return;
  yield type.name.lexeme;
  for (final arg in type.typeArguments?.arguments ?? const <TypeAnnotation>[]) {
    yield* _namedTypes(arg);
  }
}

/// The declared type of a parameter; a field parameter without one takes the
/// type its field is declared with.
TypeAnnotation? _paramType(
  FormalParameter p,
  Map<String, TypeAnnotation?> fieldTypes,
) => switch (p) {
  FieldFormalParameter() => p.type ?? fieldTypes[p.name.lexeme],
  SuperFormalParameter() => p.type,
  RegularFormalParameter() => p.type,
};

/// The asks of the facade, each a parameter a caller sets, as `Class.param`
/// for the unnamed constructor, `Class.ctor.param` for a named one and
/// `Class.method.param` for a method:
///   - every optional parameter of every public method of a class a caller
///     calls. A required parameter is not an ask by definition: it is the data
///     the call acts on, such as a key or the bytes written;
///   - every parameter of every public constructor of a class a caller builds;
///   - every parameter of every public constructor of a configuration class,
///     meaning a class that is the type of one of those parameters, followed
///     through its own constructors.
/// A class cellar only returns or emits contributes nothing, and a field is not
/// an ask: the constructor parameter that sets it is the one entry. Getters,
/// setters and static members are not asks.
Set<String> askNames() {
  final exported = {
    for (final n in exportedNames('lib/cellar.dart'))
      if (!n.full.contains('.') && !n.full.contains('(')) n.full,
  };
  final classes = <String, ClassDeclaration>{};
  for (final unit in parsedTree('lib/src').values) {
    for (final declaration in unit.declarations) {
      if (declaration is! ClassDeclaration) continue;
      final name = declaration.namePart.typeName.lexeme;
      if (exported.contains(name) && !name.startsWith('_')) {
        classes[name] = declaration;
      }
    }
  }
  final out = <String>{};
  final configs = <String>{};
  final queue = <String>[];
  void reach(TypeAnnotation? type) {
    for (final name in _namedTypes(type)) {
      if (classes.containsKey(name) &&
          !_calledByCaller.contains(name) &&
          configs.add(name)) {
        queue.add(name);
      }
    }
  }

  void addConstructors(String owner, ClassDeclaration declaration) {
    final body = declaration.body;
    if (body is! BlockClassBody) return;
    final fieldTypes = <String, TypeAnnotation?>{};
    for (final member in body.members) {
      if (member is FieldDeclaration) {
        for (final v in member.fields.variables) {
          fieldTypes[v.name.lexeme] = member.fields.type;
        }
      }
    }
    for (final member in body.members) {
      if (member is! ConstructorDeclaration) continue;
      final ctor = member.name?.lexeme;
      if (ctor != null && ctor.startsWith('_')) continue;
      for (final p in member.parameters.parameters) {
        final name = _paramName(p);
        if (name == null || name.startsWith('_')) continue;
        out.add(ctor == null ? '$owner.$name' : '$owner.$ctor.$name');
        reach(_paramType(p, fieldTypes));
      }
    }
  }

  for (final owner in _calledByCaller) {
    final declaration = classes[owner];
    if (declaration == null) continue;
    final body = declaration.body;
    if (body is BlockClassBody) {
      for (final member in body.members) {
        if (member is! MethodDeclaration) continue;
        if (member.isStatic || member.isGetter || member.isSetter) continue;
        final method = member.name.lexeme;
        if (method.startsWith('_')) continue;
        for (final p
            in member.parameters?.parameters ?? const <FormalParameter>[]) {
          final name = _paramName(p);
          if (name == null || name.startsWith('_') || !p.isOptional) {
            continue;
          }
          out.add('$owner.$method.$name');
          reach(_paramType(p, const {}));
        }
      }
    }
    if (_builtByCaller.contains(owner)) addConstructors(owner, declaration);
  }
  for (var i = 0; i < queue.length; i++) {
    addConstructors(queue[i], classes[queue[i]]!);
  }
  return out;
}

/// The names of the `ask:` tests in the ask test files.
Set<String> testNames() {
  final pattern = RegExp(r"'ask: ([A-Za-z_.]+)");
  final out = <String>{};
  for (final path in _askTestFiles) {
    if (!File(path).existsSync()) continue;
    for (final line in File(path).readAsLinesSync()) {
      for (final m in pattern.allMatches(line)) {
        out.add(m.group(1)!);
      }
    }
  }
  return out;
}

/// Every ask without a test as `missing: <ask>`, and every test that names no
/// ask as `extra: <test>`. A missing entry is removed when its test lands; a
/// line is never added here.
List<String> askLawHits() {
  final asks = askNames();
  final tests = testNames();
  return [
    for (final a in asks.toList()..sort())
      if (!tests.contains(a)) 'missing: $a',
    for (final t in tests.toList()..sort())
      if (!asks.contains(t)) 'extra: $t',
  ];
}

/// Calls an observe makes that are not how it observes: building and opening
/// the cellar, and formatting a value it already read. Any other call touches
/// the thing the ask is for, so the observation is a behaviour.
const _nonObservingCalls = {
  'open',
  'dispose',
  'toString',
  'join',
  'withBackends',
  '_openDefault',
  '_inBase',
};

/// A function expression, or the function declaration a bare identifier names.
FunctionExpression? _observeFunction(
  CompilationUnit unit,
  Expression? expression,
) {
  if (expression is FunctionExpression) return expression;
  if (expression is SimpleIdentifier) {
    for (final declaration in unit.declarations) {
      if (declaration is FunctionDeclaration &&
          declaration.name.lexeme == expression.name) {
        return declaration.functionExpression;
      }
    }
  }
  return null;
}

String _literal(Expression expression) {
  final value = switch (expression) {
    SimpleStringLiteral() => expression.value,
    AdjacentStrings() =>
      expression.strings
          .whereType<SimpleStringLiteral>()
          .map((s) => s.value)
          .join(),
    _ => expression.toSource(),
  };
  return value.replaceFirst(RegExp(r'^ask:\s*'), '').trim();
}

/// Every lowercase method or function call in a node, outside a constructor.
class _Calls extends RecursiveAstVisitor<void> {
  final names = <String>{};

  @override
  void visitMethodInvocation(MethodInvocation node) {
    final name = node.methodName.name;
    final target = node.target;
    final namedConstruction =
        target is SimpleIdentifier &&
        target.name.isNotEmpty &&
        target.name.codeUnitAt(0) >= 0x41 &&
        target.name.codeUnitAt(0) <= 0x5a;
    if (!namedConstruction &&
        name.isNotEmpty &&
        !(name.codeUnitAt(0) >= 0x41 && name.codeUnitAt(0) <= 0x5a)) {
      names.add(name);
    }
    super.visitMethodInvocation(node);
  }
}

/// The observes passed to `askLaw`, `_ask` and `_askNative` in the ask test
/// files whose body makes no call that observes a behaviour, only reading
/// fields back: the echo shape, as `ask: <ask>`.
List<String> echoObserves() {
  final found = <String>[];
  for (final path in [
    ..._askTestFiles,
    'test/platform/web/ask_law_battery.dart',
  ]) {
    if (!File(path).existsSync()) continue;
    final unit = parsed(path);
    final calls = _ObserveCalls(unit, found);
    unit.accept(calls);
  }
  found.sort();
  return found;
}

class _ObserveCalls extends RecursiveAstVisitor<void> {
  _ObserveCalls(this.unit, this.found);

  final CompilationUnit unit;
  final List<String> found;

  @override
  void visitMethodInvocation(MethodInvocation node) {
    final name = node.methodName.name;
    final args = node.argumentList.arguments;
    if (name == '_ask' || name == '_askNative' || name == 'askLaw') {
      Expression? observe;
      if (name == 'askLaw') {
        for (final arg in args) {
          if (arg is NamedArgument && arg.name.lexeme == 'observe') {
            observe = arg.argumentExpression;
          }
        }
      } else if (args.length >= 3) {
        observe = args[2].argumentExpression;
      }
      final label = args.isEmpty ? '' : _literal(args.first.argumentExpression);
      final function = _observeFunction(unit, observe);
      if (function != null) {
        final calls = _Calls();
        function.accept(calls);
        if (calls.names.every(_nonObservingCalls.contains)) {
          found.add(label);
        }
      }
    }
    super.visitMethodInvocation(node);
  }
}

void main() {
  test('every ask of the facade has an ask: test, and every ask: test names an ask', () {
    final found = askLawHits();
    expect(
      found,
      _expected,
      reason:
          'the ask hits must be exactly the expected list, which stage 2 '
          'and later stages empty:\n${found.join('\n')}',
    );
  });

  test(
    'no ask observe only reads a field back instead of seeing a behaviour',
    () {
      final found = echoObserves();
      expect(
        found,
        _expectedEchoes,
        reason:
            'an observe must see a behaviour through the public API or a seam, '
            'never a field read back:\n${found.join('\n')}',
      );
    },
  );
}

/// The asks with no test the tree has today: none. Every ask has its `ask:`
/// test, and every `ask:` test names an ask. A line is never added here.
const _expected = <String>[];

/// The echo observes the tree has today: none. A line is never added here.
const _expectedEchoes = <String>[];
