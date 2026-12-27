// vm-only: parses lib with package:analyzer.
@TestOn('vm')
/// No failure of the disk leaves the file-system backend raw: a member a caller
/// reaches meets the disk only inside a call that types the failure
/// (`reading`, `writing`, `writingFrom`, the methods of `FailureMapping`), or
/// inside a `try` that ends it.
///
/// The scan starts at what a caller holds (the backend, each object its
/// capabilities offer, and the `dispose` of each handle it gives) and follows the calls
/// into the parts of `store/`, by the types their fields and parameters name.
/// A call it cannot follow (a function kept in a field) is covered by
/// test/platform/native/file_system_every_call_battery.dart, which refuses
/// every call of the disk in turn.
library;

import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:test/test.dart';

const _root = 'lib/src/backends/file_system';

/// The classes a caller holds: every public member of them is an entry.
const _held = {
  'FileSystemBackend',
  'FileSystemVolumes',
  'FileSystemKeyLocks',
  'FileSystemMover',
  'FileSystemOtherWriters',
  'FileSystemVerifier',
  'FileSystemMaterializer',
  'FileSystemSweeper',
  'FileSystemStamper',
  'FileSystemClearer',
};

/// The calls that type a failure of what their arguments run.
const _typing = {'reading', 'writing', 'writingFrom', 'typed'};

/// The members of the disk that touch no disk.
const _pure = {
  'systemPath',
  'fileUri',
  'baseOf',
  'isFolderInUse',
  'isCrossDevice',
  'isAbsent',
  'isFolderGone',
  'mayBeFolderGoing',
  'isPathTooLong',
  'isStoreFull',
  'isReadOnlyVolume',
  'isFlushRefusal',
  'now',
  'monotonic',
};

/// A member of a class of the store, or a `dispose` closure of a handle.
typedef _Member = ({String owner, String name, AstNode body, String place});

/// The members of the store's classes and the types their fields name.
final class _Sources {
  _Sources(Map<String, String> files) {
    for (final MapEntry(key: path, value: source) in files.entries) {
      final unit = parseString(content: source).unit;
      for (final type in unit.declarations.whereType<ClassDeclaration>()) {
        _addClass(path, source, type);
      }
    }
  }

  final Map<String, Map<String, _Member>> members = {};
  final Map<String, Map<String, String>> fields = {};
  final List<_Member> disposers = [];

  void _addClass(String path, String source, ClassDeclaration type) {
    final owner = type.namePart.typeName.lexeme;
    final body = type.body;
    if (body is! BlockClassBody) return;
    final own = members[owner] = {};
    final typed = fields[owner] = {};
    for (final member in body.members) {
      if (member is FieldDeclaration) {
        final named = member.fields.type;
        if (named is! NamedType) continue;
        for (final field in member.fields.variables) {
          typed[field.name.lexeme] = named.name.lexeme;
        }
      }
      if (member is! MethodDeclaration) continue;
      final name = member.name.lexeme;
      final line = '\n'.allMatches(source.substring(0, member.offset)).length;
      own[name] = (
        owner: owner,
        name: name,
        body: member,
        place: '$path:${line + 1}',
      );
      member.accept(_Disposers(this, owner, path, source));
    }
  }
}

/// Collects each closure given as `dispose:`: it runs when the caller lets a
/// handle go, long after the call that made it.
final class _Disposers extends RecursiveAstVisitor<void> {
  _Disposers(this.sources, this.owner, this.path, this.source);

  final _Sources sources;
  final String owner;
  final String path;
  final String source;

  @override
  void visitNamedArgument(NamedArgument node) {
    final value = node.argumentExpression;
    if (node.name.lexeme == 'dispose' && value is FunctionExpression) {
      final line = '\n'.allMatches(source.substring(0, node.offset)).length;
      sources.disposers.add((
        owner: owner,
        name: 'dispose of a handle',
        body: value,
        place: '$path:${line + 1}',
      ));
    }
    super.visitNamedArgument(node);
  }
}

/// Finds the first call of a member that can throw the disk's own error.
final class _RawCalls extends RecursiveAstVisitor<void> {
  _RawCalls(this.sources, this.member, this.rawIn);

  final _Sources sources;
  final _Member member;

  /// The raw call reached through a member, or null when it lets none out.
  final String? Function(_Member member) rawIn;

  String? found;

  /// The types of the parameters of the member that name a class.
  final Map<String, String> _parameters = {};

  /// Whether [node] runs where its failure is typed or ended, below the
  /// member's own body.
  bool _isCaught(AstNode node) {
    for (
      AstNode? child = node, parent = node.parent;
      child != null && !identical(child, member.body);
      child = parent, parent = parent?.parent
    ) {
      if (parent is ArgumentList) {
        final call = parent.parent;
        if (call is MethodInvocation) {
          final name = call.methodName.name;
          if (_typing.contains(name)) return true;
          if (const {'write', 'read', 'stream', 'opening'}.contains(name) &&
              _typeOf(call.target) == 'FailureMapping') {
            return true;
          }
        }
      }
      if (parent is NamedArgument &&
          parent.name.lexeme == 'dispose' &&
          child is FunctionExpression) {
        // A handle's closure is an entry of its own.
        return true;
      }
      if (parent is TryStatement && identical(parent.body, child)) {
        for (final clause in parent.catchClauses) {
          final type = clause.exceptionType?.toSource();
          final all =
              type == null || type == 'Object' || type == 'FileSystemException';
          if (!all) continue;
          final throws = _Throws();
          clause.body.accept(throws);
          if (!throws.found) return true;
          break;
        }
      }
    }
    return false;
  }

  String? _typeOf(Expression? target) {
    switch (target) {
      case null || ThisExpression():
        return member.owner;
      case SimpleIdentifier(:final name):
        return _parameters[name] ?? sources.fields[member.owner]?[name];
      case PrefixedIdentifier(:final prefix, :final identifier):
        return sources.fields[_typeOf(prefix)]?[identifier.name];
      case PropertyAccess(:final target?, :final propertyName):
        return sources.fields[_typeOf(target)]?[propertyName.name];
      default:
        return null;
    }
  }

  void _raw(AstNode node, String what) {
    if (found != null || _isCaught(node)) return;
    found = what;
  }

  void _reach(AstNode node, String? owner, String name) {
    if (owner == 'FailureMapping') return;
    final target = sources.members[owner]?[name];
    if (target == null || found != null || _isCaught(node)) return;
    final raw = rawIn(target);
    if (raw != null) found = '${target.owner}.${target.name} > $raw';
  }

  static bool _isDisk(Expression? target) =>
      target != null && RegExp(r'(^|\.)_?os$').hasMatch(target.toSource());

  @override
  void visitRegularFormalParameter(RegularFormalParameter node) {
    final type = node.type;
    final name = node.name?.lexeme;
    if (type is NamedType && name != null) {
      _parameters[name] = type.name.lexeme;
    }
    super.visitRegularFormalParameter(node);
  }

  @override
  void visitMethodInvocation(MethodInvocation node) {
    final name = node.methodName.name;
    final target = node.realTarget;
    if (_isDisk(target)) {
      if (!_pure.contains(name)) _raw(node, node.toSource().split('(').first);
    } else if (target == null && !_isMember(name)) {
      // A function of the format or the port that is handed the disk.
      final given = node.argumentList.arguments.any(
        (argument) =>
            RegExp(r'(^|\.)os$|^_context$').hasMatch(argument.toSource()),
      );
      if (given) _raw(node, '$name(…)');
    } else if (name == 'release' &&
        target is SimpleIdentifier &&
        const {'lock', 'taken'}.contains(target.name)) {
      _raw(node, node.toSource());
    } else {
      _reach(node, _typeOf(target), name);
    }
    super.visitMethodInvocation(node);
  }

  bool _isMember(String name) =>
      sources.members[member.owner]?.containsKey(name) ?? false;

  @override
  void visitPrefixedIdentifier(PrefixedIdentifier node) {
    // A getter, or a method handed on by its name.
    _reach(node, _typeOf(node.prefix), node.identifier.name);
    super.visitPrefixedIdentifier(node);
  }
}

/// Whether a catch clause lets its error, or another, out again.
final class _Throws extends RecursiveAstVisitor<void> {
  bool found = false;

  @override
  void visitThrowExpression(ThrowExpression node) => found = true;

  @override
  void visitMethodInvocation(MethodInvocation node) {
    if (node.methodName.name == 'throwWithStackTrace') found = true;
    super.visitMethodInvocation(node);
  }
}

/// Each member a caller reaches that lets a raw failure out, with the calls
/// that lead to it. [files] is the sources by path.
List<String> rawFailures(Map<String, String> files) {
  final sources = _Sources(files);
  final known = <AstNode, String?>{};
  String? rawIn(_Member member) {
    if (known.containsKey(member.body)) return known[member.body];
    known[member.body] = null; // a member that calls itself adds nothing
    final calls = _RawCalls(sources, member, rawIn);
    member.body.accept(calls);
    return known[member.body] = calls.found;
  }

  final entries = [
    for (final owner in _held)
      for (final member in sources.members[owner]?.values ?? <_Member>[])
        if (!member.name.startsWith('_')) member,
    ...sources.disposers,
  ];
  return [
    for (final entry in entries)
      if (rawIn(entry) case final raw?)
        '${entry.place}: ${entry.owner}.${entry.name} > $raw',
  ];
}

Map<String, String> _files() => {
  for (final folder in ['$_root/store', _root])
    for (final entity in Directory(folder).listSync())
      if (entity is File &&
          entity.path.endsWith('.dart') &&
          !entity.path.endsWith('_unsupported.dart'))
        entity.path.replaceAll(r'\', '/'): entity.readAsStringSync(),
};

/// The sources with [from] in [file] replaced by [to], once.
Map<String, String> _broken(String file, String from, String to) {
  final files = _files();
  final path = files.keys.singleWhere((path) => path.endsWith('/$file'));
  expect(files[path], contains(from), reason: '$file has changed');
  files[path] = files[path]!.replaceFirst(from, to);
  return files;
}

void main() {
  test('no member a caller reaches lets a raw failure of the disk out', () {
    final files = _files();
    expect(
      rawFailures(files),
      isEmpty,
      reason:
          'run the call inside reading, writing or writingFrom of '
          'StoreOpening, or inside FailureMapping, so the caller gets a '
          'StorageError with the key it used',
    );
    final sources = _Sources(files);
    expect(sources.members['FileSystemBackend'], isNotEmpty);
    expect(
      _held,
      containsAll([
        for (final type in parseString(
          content: files['$_root/file_system_capabilities.dart']!,
        ).unit.declarations.whereType<ClassDeclaration>())
          type.namePart.typeName.lexeme,
      ]),
      reason: 'a capability object that is not an entry is not scanned',
    );
    expect(sources.disposers, isNotEmpty);
  });

  test('a mapping taken out is found', () {
    for (final (file, from, to, entry) in [
      (
        'handles.dart',
        'return _opening.writingFrom(',
        'return _unmapped(',
        'materializeStream',
      ),
      (
        'handles.dart',
        'await _failures.write(key, () => _owners.giveUp(keepFile: left.keepFile));',
        'await _owners.giveUp(keepFile: left.keepFile);',
        'dispose of a handle',
      ),
      (
        'object_listing.dart',
        '_opening.reading(prefix, _gate.checkEpoch)',
        '_gate.checkEpoch()',
        'walk',
      ),
      (
        'object_listing.dart',
        '_failures.stream(prefix, keysUnder(prefix))',
        'keysUnder(prefix)',
        'walk',
      ),
      (
        'store_clear.dart',
        'await _failures.opening(\n      () => _context.os',
        'await _unmapped(\n      () => _context.os',
        'clear',
      ),
      (
        'object_reads.dart',
        'await _opening.reading(key, () async {',
        'await _unmapped(key, () async {',
        'readStream',
      ),
      (
        'file_system_backend_io.dart',
        "await _failures.write('', () => _owners.giveUp(keepFile: keepFile));",
        'await _owners.giveUp(keepFile: keepFile);',
        'dispose',
      ),
      (
        'volume_folders.dart',
        'try {\n      final change = await _gate.mayFillOrNull();\n'
            '      if (change == null) return;\n      await',
        'final change = await _gate.mayFillOrNull();\n'
            '    if (change == null) return;\n    try {\n      await',
        'delete',
      ),
      (
        'volume_folders.dart',
        'return _opening.reading(key, () async {',
        'return _unmapped(key, () async {',
        'size',
      ),
      (
        'object_commit.dart',
        'await _opening.writing(key, () async {',
        'await _unmapped(key, () async {',
        'write',
      ),
    ]) {
      expect(
        rawFailures(_broken(file, from, to)),
        contains(contains('.$entry > ')),
        reason: '$file without "$from"',
      );
    }
  });
}
