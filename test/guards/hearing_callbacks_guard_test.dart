// vm-only: parses lib with package:analyzer.
@TestOn('vm')
/// A callback of the application that only hears cannot fail cellar's work: in
/// lib it is called inside `tell` (`lib/src/foundation/callbacks.dart`) and
/// nowhere else.
library;

import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:test/test.dart';

/// The hearing callbacks an application passes in, and `notice`, the name lib
/// gives an `onNotice` it holds on to. A new one is added here with its
/// parameter. The asking ones (`canEvict`, `trustedNow`, a move's `filter`, a
/// key resolver) are not hearing ones: their answer decides.
const _hearing = {
  'onNotice',
  'onEvicted',
  'onEvictionError',
  'onProgress',
  'notice',
};

/// The name of a callback without the underscore of a private field.
String _plain(String name) => name.startsWith('_') ? name.substring(1) : name;

/// The last name of the expression [node]: `onNotice` of `_context.onNotice`,
/// of `onNotice!` and of `(onNotice)`.
String? _nameOf(Expression? node) => switch (node) {
  SimpleIdentifier() => node.name,
  PrefixedIdentifier() => node.identifier.name,
  PropertyAccess() => node.propertyName.name,
  PostfixExpression() => _nameOf(node.operand),
  ParenthesizedExpression() => _nameOf(node.expression),
  _ => null,
};

bool _isHearing(Expression? node) {
  final name = _nameOf(node);
  return name != null && _hearing.contains(_plain(name));
}

/// Collects the calls of a hearing callback outside `tell`, and the variables
/// that hold one under a name the scan would not know.
class _Calls extends RecursiveAstVisitor<void> {
  final List<AstNode> bare = [];
  int told = 0;

  void _called(AstNode node) {
    final inTell =
        node.thisOrAncestorMatching(
          (parent) =>
              parent is ArgumentList &&
              parent.parent is MethodInvocation &&
              (parent.parent! as MethodInvocation).target == null &&
              (parent.parent! as MethodInvocation).methodName.name == 'tell',
        ) !=
        null;
    inTell ? told++ : bare.add(node);
  }

  @override
  void visitMethodInvocation(MethodInvocation node) {
    final name = node.methodName.name;
    if (name == 'call') {
      if (_isHearing(node.realTarget)) _called(node);
    } else if (_hearing.contains(_plain(name)) &&
        // `host.notice(message)` is a method of lib's own, which tells.
        (node.target == null || name != 'notice')) {
      _called(node);
    }
    super.visitMethodInvocation(node);
  }

  @override
  void visitFunctionExpressionInvocation(FunctionExpressionInvocation node) {
    if (_isHearing(node.function)) _called(node);
    super.visitFunctionExpressionInvocation(node);
  }

  @override
  void visitVariableDeclaration(VariableDeclaration node) {
    if (_isHearing(node.initializer) &&
        !_hearing.contains(_plain(node.name.lexeme))) {
      bare.add(node);
    }
    super.visitVariableDeclaration(node);
  }
}

_Calls _callsIn(String source) {
  final calls = _Calls();
  parseString(content: source).unit.accept(calls);
  return calls;
}

void main() {
  test('lib calls a hearing callback of the application only inside tell', () {
    final problems = <String>[];
    var told = 0;
    for (final entity in Directory('lib').listSync(recursive: true)) {
      if (entity is! File || !entity.path.endsWith('.dart')) continue;
      final source = entity.readAsStringSync();
      final calls = _callsIn(source);
      told += calls.told;
      for (final node in calls.bare) {
        final line = '\n'.allMatches(source.substring(0, node.offset)).length;
        problems.add('${entity.path}:${line + 1}: $node');
      }
    }
    expect(
      problems,
      isEmpty,
      reason:
          'a throw here fails the work: call it as tell(() => …) from '
          'lib/src/foundation/callbacks.dart',
    );
    expect(told, greaterThan(20), reason: 'the scan finds the calls of lib');
  });

  test('the scan refuses every form of a bare call, and passes a told one', () {
    for (final body in [
      'onNotice?.call("m");',
      '_onNotice!("m");',
      '_context.onNotice?.call("m");',
      'options.onProgress?.call(1, null);',
      'options.onProgress!(1, null);',
      'if (onNotice != null) onNotice("m");',
      'bucket.lifecycle?.onEvicted?.call("b", e, r);',
      'try { onNotice?.call("m"); } catch (_) {}',
      'final hear = onNotice; hear?.call("m");',
    ]) {
      expect(_callsIn('void f() { $body }').bare, isNotEmpty, reason: body);
    }
    for (final body in [
      'tell(() => onNotice?.call("m"));',
      'tell(() { options.onProgress?.call(1, null); });',
      'final notice = onNotice; tell(() => notice!("m"));',
      'host.notice("m");',
      'g(onNotice: onNotice);',
    ]) {
      expect(_callsIn('void f() { $body }').bare, isEmpty, reason: body);
    }
  });
}
