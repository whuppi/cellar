// Ask mutation: an ask test is real only when cellar stops reading
// the ask and the test fails.
//
// For one ask (or every ask), this analyzer walks lib/ for every read of the
// ask's field, or of the parameter where it is used directly, and replaces
// each read on a copy of the tree with the ask's default value (or, with no
// default, the other value in the test's `values`, else a value of the
// declared type). It then runs that ask's test in the copy and records:
//
// - killed: the test failed, so the test depends on cellar reading the ask;
// - survived: the test stayed green, so it is hollow;
// - no read: cellar has no read of the ask, so nothing honours it.
//
// Usage: dart run tool/ask_mutation.dart [ask]
//
// It is too slow for every commit and runs before a release.
library;

import 'dart:async';
import 'dart:io';

import 'package:analyzer/dart/analysis/analysis_context_collection.dart';
import 'package:analyzer/dart/analysis/results.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:analyzer/dart/element/element.dart';

import '../test/guards/api_surface.dart';

const _batteryFiles = [
  'test/batteries/ask_law_battery.dart',
  'test/platform/native/ask_law_battery.dart',
  'test/platform/web/ask_law_battery.dart',
];

const _runners = {
  'test/batteries/ask_law_battery.dart':
      'test/runners/native_runner_test.dart',
  'test/platform/native/ask_law_battery.dart':
      'test/runners/native_file_system_runner_test.dart',
  'test/platform/web/ask_law_battery.dart':
      'test/runners/web_runner_test.dart',
};

const _builtByCaller = {'Cellar'};
const _calledByCaller = {'Cellar', 'Volumes'};

final class _Ask {
  _Ask({
    required this.name,
    required this.owner,
    required this.path,
    required this.constructor,
    required this.method,
    required this.parameter,
  });

  final String name;
  final String owner;
  final String path;
  final ConstructorDeclaration? constructor;
  final MethodDeclaration? method;
  final FormalParameter parameter;

  /// The public name of the parameter (`this._x` is `x`).
  String get paramName {
    final lexeme = switch (parameter) {
      FieldFormalParameter(:final name) => name.lexeme,
      SuperFormalParameter(:final name) => name.lexeme,
      RegularFormalParameter(:final name) => name?.lexeme ?? '',
    };
    return lexeme.replaceFirst(RegExp('^_'), '');
  }
}

final class _ReadSite {
  _ReadSite(
    this.path,
    this.start,
    this.end, {
    this.bareInterpolation = false,
    this.receiver,
  });

  final String path;
  final int start;
  final int end;
  final bool bareInterpolation;
  final String? receiver;
  String replacement = '';
}

final class _Result {
  _Result(this.ask, this.replacement, this.reads, this.files, this.state);

  final String ask;
  final String replacement;
  final int reads;
  final int files;

  /// `killed`, `survived` or `error: ...`.
  final String state;
}

String _paramPublicName(FormalParameter p) => switch (p) {
  FieldFormalParameter() => p.name.lexeme.replaceFirst(RegExp('^_'), ''),
  SuperFormalParameter() => p.name.lexeme,
  RegularFormalParameter() => p.name?.lexeme ?? '',
};

TypeAnnotation? _paramType(
  FormalParameter p,
  Map<String, TypeAnnotation?> fieldTypes,
) => switch (p) {
  FieldFormalParameter() => p.type ?? fieldTypes[p.name.lexeme],
  SuperFormalParameter() => p.type,
  RegularFormalParameter() => p.type,
};

Iterable<String> _namedTypes(TypeAnnotation? type) sync* {
  if (type is! NamedType) return;
  yield type.name.lexeme;
  for (final arg in type.typeArguments?.arguments ?? const <TypeAnnotation>[]) {
    yield* _namedTypes(arg);
  }
}

/// The asks of the facade, with the resolved declaration node of each.
List<_Ask> _discover(Map<String, ResolvedUnitResult> units) {
  final exported = {
    for (final n in exportedNames('lib/cellar.dart'))
      if (!n.full.contains('.') && !n.full.contains('(')) n.full,
  };
  final classes = <String, (String, ClassDeclaration)>{};
  final paths = units.keys.toList()..sort();
  for (final path in paths) {
    for (final declaration in units[path]!.unit.declarations) {
      if (declaration is! ClassDeclaration) continue;
      final name = declaration.namePart.typeName.lexeme;
      if (exported.contains(name) && !name.startsWith('_')) {
        classes[name] = (path, declaration);
      }
    }
  }

  final asks = <String, _Ask>{};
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

  void addConstructors(String owner) {
    final (path, declaration) = classes[owner]!;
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
        final name = switch (p) {
          FieldFormalParameter() => p.name.lexeme.replaceFirst(
            RegExp('^_'),
            '',
          ),
          SuperFormalParameter() => p.name.lexeme,
          RegularFormalParameter() => p.name?.lexeme,
        };
        if (name == null || name.startsWith('_')) continue;
        final askName = ctor == null ? '$owner.$name' : '$owner.$ctor.$name';
        asks.putIfAbsent(
          askName,
          () => _Ask(
            name: askName,
            owner: owner,
            path: path,
            constructor: member,
            method: null,
            parameter: p,
          ),
        );
        reach(_paramType(p, fieldTypes));
      }
    }
  }

  for (final owner in _calledByCaller) {
    final found = classes[owner];
    if (found == null) continue;
    final (path, declaration) = found;
    final body = declaration.body;
    if (body is BlockClassBody) {
      for (final member in body.members) {
        if (member is! MethodDeclaration) continue;
        if (member.isStatic || member.isGetter || member.isSetter) continue;
        final method = member.name.lexeme;
        if (method.startsWith('_')) continue;
        for (final p
            in member.parameters?.parameters ?? const <FormalParameter>[]) {
          final name = _paramPublicName(p);
          if (name.isEmpty || name.startsWith('_') || !p.isOptional) continue;
          final askName = '$owner.$method.$name';
          asks.putIfAbsent(
            askName,
            () => _Ask(
              name: askName,
              owner: owner,
              path: path,
              constructor: null,
              method: member,
              parameter: p,
            ),
          );
          reach(_paramType(p, const {}));
        }
      }
    }
    if (_builtByCaller.contains(owner)) addConstructors(owner);
  }
  for (var i = 0; i < queue.length; i++) {
    addConstructors(queue[i]);
  }
  final names = asks.keys.toList()..sort();
  return [for (final name in names) asks[name]!];
}

/// The values of the ask's test, as source text from `test/batteries` or
/// `test/platform`, when the test passes a list to `askLaw`, `_ask` or
/// `_askNative`.
Map<String, List<String>> _testValues(Set<String> asks) {
  final out = <String, List<String>>{};
  for (final path in _batteryFiles) {
    if (!File(path).existsSync()) continue;
    final unit = parsed(path);
    final visitor = _ValuesVisitor(asks, out);
    unit.accept(visitor);
  }
  return out;
}

String _literalText(Expression expression) {
  final value = switch (expression) {
    SimpleStringLiteral() => expression.value,
    AdjacentStrings() => expression.strings
        .whereType<SimpleStringLiteral>()
        .map((s) => s.value)
        .join(),
    _ => expression.toSource(),
  };
  return value.replaceFirst(RegExp(r'^ask:\s*'), '').trim();
}

class _ValuesVisitor extends RecursiveAstVisitor<void> {
  _ValuesVisitor(this.asks, this.out);

  final Set<String> asks;
  final Map<String, List<String>> out;

  @override
  void visitMethodInvocation(MethodInvocation node) {
    final name = node.methodName.name;
    if (name == '_ask' || name == '_askNative' || name == 'askLaw') {
      final args = node.argumentList.arguments;
      if (args.isEmpty) {
        super.visitMethodInvocation(node);
        return;
      }
      final label = _literalText(args.first.argumentExpression);
      String? ask;
      if (asks.contains(label)) {
        ask = label;
      } else {
        for (final candidate in asks) {
          if (label.startsWith('$candidate ')) {
            ask = candidate;
            break;
          }
        }
      }
      Expression? values;
      if (name == 'askLaw') {
        for (final arg in args) {
          if (arg is NamedArgument && arg.name.lexeme == 'values') {
            values = arg.argumentExpression;
          }
        }
      } else if (args.length >= 2) {
        values = args[1].argumentExpression;
      }
      if (ask != null && values is ListLiteral) {
        out[ask] = [
          for (final element in values.elements) element.toSource(),
        ];
      }
    }
    super.visitMethodInvocation(node);
  }
}

bool _simpleValue(String source) {
  final text = source.trim();
  if (text == 'true' || text == 'false' || text == 'null') return true;
  if (RegExp(r'^-?\d+$').hasMatch(text)) return true;
  if (RegExp(r"^'[^'\\$]*'$").hasMatch(text)) return true;
  if (RegExp(r'^"[^"\\$]*"$').hasMatch(text)) return true;
  if (RegExp(r'^[A-Z]\w*\.[a-zA-Z]\w*$').hasMatch(text)) return true;
  if (RegExp(r'^const\s+Duration\([^()]*\)$').hasMatch(text)) return true;
  return false;
}

bool _nullable(String display) => display.trim().endsWith('?');

/// A value of the declared type, for an ask with no default and no literal in
/// the test's values.
String _typeValue(String display) {
  final type = display.trim();
  if (_nullable(type)) return '(null as dynamic)';
  switch (type) {
    case 'String':
      return "''";
    case 'bool':
      return 'false';
    case 'int':
      return '0';
    case 'double':
      return '0.0';
    case 'Duration':
      return 'Duration.zero';
  }
  final map = RegExp(r'^Map<(.+)>$').firstMatch(type);
  if (map != null) return 'const <${map.group(1)}>{}';
  final list = RegExp(r'^List<(.+)>$').firstMatch(type);
  if (list != null) return 'const <${list.group(1)}>[]';
  final set = RegExp(r'^Set<(.+)>$').firstMatch(type);
  if (set != null) return 'const <${set.group(1)}>{}';
  return '(null as dynamic)';
}

String _mutationFor(
  _Ask ask,
  List<String>? testValues,
  String? targetType,
) {
  String safe(String value) {
    final text = value.trim();
    if (text == 'null') return 'null as dynamic';
    return value;
  }

  final clause = ask.parameter.defaultClause;
  if (clause != null) return safe(clause.value.toSource());
  if (testValues != null) {
    for (final value in testValues.reversed) {
      if (_simpleValue(value)) return safe(value);
    }
  }
  final type = targetType ?? 'dynamic';
  return _typeValue(type);
}

final class _Library {
  _Library(this.units, this.readsByElement);

  final Map<String, ResolvedUnitResult> units;
  final Map<Element, List<_ReadSite>> readsByElement;

  Map<String, List<_ReadSite>> readsFor(Element target) {
    final out = <String, List<_ReadSite>>{};
    for (final key in targetKeys(target)) {
      for (final site in readsByElement[key] ?? const <_ReadSite>[]) {
        out.putIfAbsent(site.path, () => []).add(site);
      }
    }
    for (final list in out.values) {
      list.sort((a, b) => a.start.compareTo(b.start));
    }
    return out;
  }
}

Set<Element> targetKeys(Element target) {
  if (target is FieldElement) {
    final getter = target.getter;
    return {
      target.baseElement,
      if (getter != null) getter.baseElement,
    };
  }
  return {target.baseElement};
}

Element? _targetElement(FormalParameter p) {
  final element = p.declaredFragment?.element;
  if (element is FieldFormalParameterElement) {
    return element.field;
  }
  if (element is FormalParameterElement) return element;
  return element;
}

/// Every identifier read in lib/, by the element it resolves to.
Future<_Library> _scanLibrary(String root) async {
  final lib = '$root/lib';
  final paths = Directory(lib)
      .listSync(recursive: true)
      .whereType<File>()
      .map((f) => f.path)
      .where((p) => p.endsWith('.dart'))
      .toList()
    ..sort();
  final collection = AnalysisContextCollection(includedPaths: [lib]);
  final units = <String, ResolvedUnitResult>{};
  final reads = <Element, List<_ReadSite>>{};
  final seen = <String>{};
  for (final path in paths) {
    final context = collection.contextFor(path);
    final result = await context.currentSession.getResolvedUnit(path);
    if (result is! ResolvedUnitResult) continue;
    final rel = path.substring(root.length + 1);
    units[rel] = result;
    result.unit.accept(_ReadCollector(rel, reads, seen));
  }
  return _Library(units, reads);
}

class _ReadCollector extends RecursiveAstVisitor<void> {
  _ReadCollector(this.path, this.reads, this.seen);

  final String path;
  final Map<Element, List<_ReadSite>> reads;
  final Set<String> seen;

  @override
  void visitSimpleIdentifier(SimpleIdentifier node) {
    final element = node.element;
    final parent = node.parent;
    final declarationName =
        parent is ConstructorFieldInitializer &&
        parent.fieldName.offset == node.offset &&
        parent.fieldName.end == node.end;
    final assignmentTarget =
        parent is AssignmentExpression &&
        parent.leftHandSide.offset == node.offset &&
        parent.leftHandSide.end == node.end;
    if (element != null &&
        !node.inDeclarationContext() &&
        !declarationName &&
        !assignmentTarget &&
        !(node.inSetterContext() && !node.inGetterContext())) {
      AstNode expression = node;
      var bareInterpolation = false;
      String? receiver;
      if (parent is PropertyAccess &&
          parent.propertyName.offset == node.offset &&
          parent.propertyName.end == node.end) {
        expression = parent;
        receiver = parent.target?.toSource();
      } else if (parent is PrefixedIdentifier &&
          parent.identifier.offset == node.offset &&
          parent.identifier.end == node.end) {
        expression = parent;
        receiver = parent.prefix.toSource();
      } else if (parent is InterpolationExpression &&
          parent.expression.offset == node.offset &&
          parent.expression.end == node.end &&
          parent.leftBracket.lexeme == r'$') {
        bareInterpolation = true;
      }
      final key = '$path:${expression.offset}:${expression.end}';
      if (seen.add(key)) {
        reads
            .putIfAbsent(element.baseElement, () => [])
            .add(
              _ReadSite(
                path,
                expression.offset,
                expression.end,
                bareInterpolation: bareInterpolation,
                receiver: receiver,
              ),
            );
      }
    }
    super.visitSimpleIdentifier(node);
  }
}

String _runnerFor(String ask) {
  final pattern = RegExp(
    "'ask: ${RegExp.escape(ask)}(?:'| \\()",
  );
  for (final path in _batteryFiles) {
    if (!File(path).existsSync()) continue;
    if (pattern.hasMatch(File(path).readAsStringSync())) {
      return _runners[path]!;
    }
  }
  throw StateError('no ask test file holds $ask');
}

Future<void> _copyTree(String from, Directory to) async {
  void copyFile(String rel) {
    final target = File('${to.path}/$rel');
    target.parent.createSync(recursive: true);
    File('$from/$rel').copySync(target.path);
  }

  void copyDir(String rel) {
    final sourceDir = Directory('$from/$rel');
    for (final entity in sourceDir.listSync(recursive: true)) {
      final child = entity.path.substring(from.length + 1);
      if (entity is Directory) {
        Directory('${to.path}/$child').createSync(recursive: true);
      } else if (entity is File) {
        copyFile(child);
      }
    }
  }

  copyDir('lib');
  copyDir('test');
  for (final rel in [
    'pubspec.yaml',
    'pubspec.lock',
    'analysis_options.yaml',
    'dart_test.yaml',
  ]) {
    if (File('$from/$rel').existsSync()) copyFile(rel);
  }
  for (final rel in [
    '.dart_tool/package_config.json',
    '.dart_tool/package_graph.json',
  ]) {
    if (File('$from/$rel').existsSync()) copyFile(rel);
  }
}

Future<void> main(List<String> args) async {
  final root = Directory.current.path;
  final wanted = args.isEmpty ? null : args.toSet();
  final library = await _scanLibrary(root);
  final asks = _discover(library.units);
  final values = _testValues({for (final a in asks) a.name});

  final selected = wanted == null
      ? asks
      : asks.where((a) => wanted.contains(a.name)).toList();
  if (wanted != null) {
    for (final name in wanted) {
      if (!asks.any((a) => a.name == name)) {
        stderr.writeln('no ask named $name');
        exitCode = 2;
        return;
      }
    }
  }

  final temp = Directory.systemTemp.createTempSync('cellar_ask_mutation_');
  final results = <_Result>[];
  try {
    await _copyTree(root, temp);
    final dart = Platform.resolvedExecutable;
    final originals = <String, String>{};
    for (final rel in library.units.keys) {
      originals[rel] = File('$root/$rel').readAsStringSync();
    }

    for (final ask in selected) {
      final target = _targetElement(ask.parameter);
      if (target == null) {
        stderr.writeln('NO READ: ${ask.name} has no resolved declaration');
        exitCode = 2;
        return;
      }
      final byPath = library.readsFor(target);
      final total = byPath.values.fold<int>(0, (sum, l) => sum + l.length);
      if (total == 0) {
        stderr.writeln(
          'NO READ: ${ask.name} is read nowhere in lib/; '
          'cellar does not honour this ask',
        );
        exitCode = 2;
        return;
      }
      final type = target is VariableElement
          ? target.type.getDisplayString()
          : null;
      final replacement = _mutationFor(ask, values[ask.name], type);
      final patched = <String, String>{};
      for (final entry in byPath.entries) {
        final source = originals[entry.key]!;
        final edits = [...entry.value]
          ..sort((a, b) => b.start.compareTo(a.start));
        var text = source;
        var lastStart = text.length + 1;
        for (final site in edits) {
          if (site.end > lastStart) continue;
          var replacementValue = replacement;
          if (site.receiver != null && replacementValue == 'null as dynamic') {
            replacementValue = 'null';
          }
          final value = site.bareInterpolation
              ? '{($replacementValue)}'
              : site.receiver != null
              ? '((${site.receiver}, ($replacementValue)).\$2)'
              : '($replacementValue)';
          site.replacement = value;
          text = text.replaceRange(site.start, site.end, site.replacement);
          lastStart = site.start;
        }
        patched[entry.key] = text;
        File('${temp.path}/${entry.key}').writeAsStringSync(text);
      }

      final runner = _runnerFor(ask.name);
      final pattern = RegExp.escape('ask: ${ask.name}');
      final process = await Process.start(
        dart,
        [
          'test',
          runner,
          '--timeout=1x',
          '-p',
          'vm',
          '--concurrency=1',
          '--name',
          pattern,
        ],
        workingDirectory: temp.path,
      );
      final out = StringBuffer();
      final err = StringBuffer();
      final outDone = process.stdout
          .transform(const SystemEncoding().decoder)
          .listen(out.write)
          .asFuture<void>();
      final errDone = process.stderr
          .transform(const SystemEncoding().decoder)
          .listen(err.write)
          .asFuture<void>();
      final code = await process.exitCode.timeout(
        const Duration(seconds: 120),
        onTimeout: () {
          process.kill();
          return -1;
        },
      );
      await Future.wait([outDone, errDone]);
      for (final rel in patched.keys) {
        File('${temp.path}/$rel').writeAsStringSync(originals[rel]!);
      }
      final output = '$out$err';
      final compileError = output.contains('Failed to load "');
      final state = compileError
          ? 'error: mutation did not compile\n${_lastLines(output)}'
          : code == 0
          ? 'survived'
          : 'killed';
      results.add(
        _Result(
          ask.name,
          replacement,
          total,
          patched.length,
          state,
        ),
      );
      stdout.writeln(
        '${ask.name}\t${state.split('\n').first}\t$replacement\t'
        '$total reads in ${patched.length} files',
      );
      if (compileError) {
        stdout.writeln(state.split('\n').skip(1).join('\n'));
      }
    }
  } finally {
    if (temp.existsSync()) temp.deleteSync(recursive: true);
  }

  final killed = results.where((r) => r.state == 'killed').toList();
  final survived = results.where((r) => r.state == 'survived').toList();
  final errors = results.where((r) => r.state.startsWith('error')).toList();
  stdout.writeln(
    'KILLED: ${killed.length}, SURVIVED: ${survived.length}, '
    'ERRORS: ${errors.length}',
  );
  if (survived.isNotEmpty) {
    stdout.writeln('SURVIVED:');
    for (final r in survived) {
      stdout.writeln('  ${r.ask}  (${r.replacement})');
    }
  }
  if (errors.isNotEmpty) {
    stdout.writeln('ERRORS:');
    for (final r in errors) {
      stdout.writeln('  ${r.ask}: ${r.state}');
    }
  }
  if (survived.isNotEmpty || errors.isNotEmpty) exitCode = 1;
}

String _lastLines(String text) {
  final lines = text.split('\n').where((l) => l.trim().isNotEmpty).toList();
  return lines.skip(lines.length > 15 ? lines.length - 15 : 0).join('\n');
}
