// vm-only: reads lib with dart:io and parses it with the analyzer.
@TestOn('vm')
library;

import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:test/test.dart';

/// The part store's write gate: every call that changes the caller's store
/// takes the `leave` token first, and only the door forwards to the store.
///
/// - The four mutators of the door (`writeRecord`, `deleteRecord`, `putPart`,
///   `deleteParts`) are called in lib/src/backends/part_store/ only with the
///   token named `leave` as their first argument, and only the door's own file
///   may call them without it.
/// - A `MayChange` is made only in store_mark.dart.
/// - No lib/ code names a token maker meant for tests.

const _partStoreRoot = 'lib/src/backends/part_store';
const _door = '$_partStoreRoot/spec_checked_part_store.dart';
const _mark = '$_partStoreRoot/store/store_mark.dart';
const _mutators = {'writeRecord', 'deleteRecord', 'putPart', 'deleteParts'};
final _testMaker = RegExp(
  r'(maychangefortest|tokenfortest|testtoken|testmaychange)',
  caseSensitive: false,
);
final _tokenMaker = RegExp(r'MayChange\._\(');

List<String> _dartUnder(String folder) =>
    Directory(folder)
        .listSync(recursive: true)
        .whereType<File>()
        .map((f) => f.path.replaceAll(r'\', '/'))
        .where((p) => p.endsWith('.dart'))
        .toList()
      ..sort();

int _lineOf(String source, int offset) =>
    '\n'.allMatches(source.substring(0, offset)).length + 1;

/// The gate's findings in [source] at [path]: one `path:line: reason` each.
List<String> writeGateFindings(String path, String source) {
  final findings = <String>[];
  final unit = parseString(content: source, throwIfDiagnostics: false).unit;
  if (path != _mark) {
    for (final match in _tokenMaker.allMatches(source)) {
      findings.add(
        '$path:${_lineOf(source, match.start)}: a MayChange is made outside '
        'store_mark.dart',
      );
    }
  }
  for (final match in _testMaker.allMatches(source)) {
    findings.add(
      '$path:${_lineOf(source, match.start)}: ${match.group(0)} names a test '
      'token maker',
    );
  }
  unit.accept(
    _GateVisitor(
      onInvocation: (node) {
        if (!_mutators.contains(node.methodName.name)) return;
        if (path == _door) return;
        final args = node.argumentList.arguments;
        final first = args.isEmpty ? null : args.first;
        if (first is SimpleIdentifier && first.name == 'leave') return;
        findings.add(
          '$path:${_lineOf(source, node.offset)}: '
          '${node.methodName.name} is called without the leave token',
        );
      },
    ),
  );
  return findings;
}

final class _GateVisitor extends RecursiveAstVisitor<void> {
  _GateVisitor({required this.onInvocation});

  final void Function(MethodInvocation node) onInvocation;

  @override
  void visitMethodInvocation(MethodInvocation node) {
    onInvocation(node);
    super.visitMethodInvocation(node);
  }
}

void main() {
  test('part store: a mutator is called with the leave token, and a token is '
      'made only in store_mark.dart', () {
    final findings = <String>[];
    for (final path in _dartUnder(_partStoreRoot)) {
      findings.addAll(writeGateFindings(path, File(path).readAsStringSync()));
    }
    for (final path in _dartUnder('lib')) {
      if (path.startsWith(_partStoreRoot)) continue;
      findings.addAll(
        writeGateFindings(
          path,
          File(path).readAsStringSync(),
        ).where((f) => f.contains('test token maker')),
      );
    }
    expect(
      findings,
      isEmpty,
      reason:
          'a change of a part store takes its MayChange from the mark:\n'
          '${findings.join('\n')}',
    );
  });

  test('the gate names a raw call, a token made elsewhere and a test token '
      'maker', () {
    expect(
      writeGateFindings(
        '$_partStoreRoot/store/part_listing.dart',
        'void f(p) { p.writeRecord(key, bytes); }',
      ),
      hasLength(1),
    );
    expect(
      writeGateFindings(
        '$_partStoreRoot/store/part_changes.dart',
        'void f(store) { store.deleteParts(leave, generation); }',
      ),
      isEmpty,
      reason: 'sample: a mutator with the token is allowed',
    );
    expect(
      writeGateFindings(
        '$_partStoreRoot/store/part_changes.dart',
        'void f() { final t = MayChange._(store); }',
      ),
      hasLength(1),
      reason: 'sample: a token made outside store_mark.dart is reported',
    );
    expect(
      writeGateFindings(
        'lib/src/cellar/x.dart',
        'Object testMayChange() => null;',
      ),
      hasLength(1),
      reason: 'sample: a test token maker in lib is reported',
    );
  });
}
