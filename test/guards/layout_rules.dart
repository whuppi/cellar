import 'dart:convert';
import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';

import 'import_scan.dart';

/// One breach a layout rule finds. [count] is 1 for an occurrence; the size
/// rule counts the lines of a file.
final class Breach {
  const Breach(this.rule, this.file, this.what, [this.count = 1]);

  final String rule;
  final String file;
  final String what;
  final int count;
}

/// What one rule found: the files it looked at, and its breaches.
final class RuleRun {
  const RuleRun(this.rule, this.description, this.checked, this.breaches);

  final String rule;
  final String description;
  final int checked;
  final List<Breach> breaches;
}

const _src = 'lib/src/';
const _os = 'lib/src/backends/file_system/os/';
const _dissolved = ['lib/src/core/', 'lib/src/event_loop/'];
const _sizeLimit = 600;

/// One string that a tool writes, line for line the text of a JSON file. It has
/// no code to read, so the size limit does not apply to it.
const _vectorText = 'lib/src/testing/seal_cipher/seal_vectors.dart';

String _read(String path) => File(path).readAsStringSync();

CompilationUnit _parse(String source) =>
    parseString(content: source, throwIfDiagnostics: false).unit;

String _basename(String path) => path.split('/').last;

/// The layer a file of `lib/src/` belongs to in the target layout, or null for
/// a file the target does not place: core/, event_loop/ and the libraries.
String? layerOf(String path) {
  if (!path.startsWith(_src)) return null;
  final parts = path.substring(_src.length).split('/');
  return switch (parts.first) {
    'foundation' ||
    'contract' ||
    'rules' ||
    'cellar' ||
    'testing' ||
    'encryption' ||
    'format' => parts.first,
    'backends' ||
    'decorators' when parts.length > 2 => '${parts[0]}/${parts[1]}',
    _ => null,
  };
}

/// The layer of a path a file imports: a layer, `dissolved` for a folder the
/// target dissolves, or `other` for a library or an unplaced file.
String _layerOfTarget(String target) {
  if (_dissolved.any((p) => target.startsWith(p))) return 'dissolved';
  return layerOf(target) ?? 'other';
}

/// Whether [path] is in one of the three seams of the foundation: the turn of
/// the event loop, the elapsed-time reading behind the clock, and the buffer a
/// chunk is gathered in.
bool _foundationSeam(String path) =>
    path.startsWith('lib/src/foundation/chunk_buffer/') ||
    path.startsWith('lib/src/foundation/event_loop/') ||
    path.startsWith('lib/src/foundation/monotonic/');

/// The breach of one import [uri] written in [path], which is in [layer], under
/// the layer law, or null.
String? _lawBreach(String path, String layer, String uri) {
  if (uri.startsWith('dart:')) {
    final library = uri.substring('dart:'.length);
    final banned = switch (layer) {
      'foundation' =>
        _foundationSeam(path) ? const <String>[] : const ['io', 'js_interop'],
      'contract' ||
      'rules' ||
      'format' ||
      'encryption' => const ['io', 'js_interop', 'ffi'],
      _ => const <String>[],
    };
    return banned.contains(library) ? 'imports $uri' : null;
  }
  final resolved = resolveTarget(path, uri);
  if (resolved == null) {
    const pure = {'foundation', 'contract', 'rules', 'format', 'encryption'};
    final package = uri.split('/').first.substring('package:'.length);
    final allowed =
        package == 'meta' || (_foundationSeam(path) && package == 'web');
    return pure.contains(layer) && !allowed ? 'imports $uri (a package)' : null;
  }
  final target = _layerOfTarget(resolved);
  if (target == 'dissolved') return 'imports $uri (core/ or event_loop/)';
  if (target == 'other') return null;
  if (layer == 'testing') return null;
  if (layer == 'cellar') {
    return target == 'testing' ? 'imports $uri (testing)' : null;
  }
  final allowed = switch (layer) {
    'foundation' => const {'foundation'},
    'contract' => const {'contract', 'foundation'},
    'rules' => const {'rules', 'format', 'contract', 'foundation'},
    'format' => const {'format', 'contract', 'foundation'},
    'encryption' => const {'encryption', 'contract', 'foundation'},
    _ => {
      layer,
      'foundation',
      'contract',
      'rules',
      'format',
      if (layer.startsWith('decorators/')) 'encryption',
    },
  };
  return allowed.contains(target) ? null : 'imports $uri ($target)';
}

/// The breach of the layer law when [path] imports [uri], or null when the law
/// allows it or does not place [path].
String? layerBreach(String path, String uri) {
  final layer = layerOf(path);
  return layer == null ? null : _lawBreach(path, layer, uri);
}

RuleRun _l1(List<String> files) {
  final out = <Breach>[];
  var checked = 0;
  for (final path in files) {
    final layer = layerOf(path);
    if (layer == null) continue;
    checked++;
    for (final directive in directivesOf(_read(path))) {
      for (final uri in directive.uris) {
        final what = _lawBreach(path, layer, uri);
        if (what != null) out.add(Breach('L1', path, what));
      }
    }
  }
  return RuleRun(
    'L1',
    'a file imports only the layers the layer law allows',
    checked,
    out,
  );
}

final _platformRead = RegExp(r'\bPlatform\.(\w+)');

RuleRun _p1(List<String> files) {
  final out = <Breach>[];
  for (final path in files) {
    if (path == '${_os}current_file_system_os.dart') continue;
    for (final m in _platformRead.allMatches(_read(path))) {
      out.add(Breach('P1', path, 'reads Platform.${m.group(1)}'));
    }
  }
  return RuleRun(
    'P1',
    'Platform. is read in os/current_file_system_os.dart and nowhere else',
    files.length,
    out,
  );
}

final _platformFolder = RegExp(
  r'^lib/src/backends/file_system/os/platform/([^/]+)/',
);
final _sharedFolder = RegExp(
  r'^lib/src/backends/file_system/os/shared/([^/]+)/',
);

/// The platform or shared folder of a path under os/, as `platform:linux` or
/// `shared:unix`, or null.
String? _identity(String path) {
  final platform = _platformFolder.firstMatch(path);
  if (platform != null) return 'platform:${platform.group(1)}';
  final shared = _sharedFolder.firstMatch(path);
  if (shared != null) return 'shared:${shared.group(1)}';
  return null;
}

/// The shared layer an import of [target] reaches, or null.
String? _sharedNamed(String target) =>
    _sharedFolder.firstMatch(target)?.group(1);

RuleRun _p2(List<String> files) {
  final out = <Breach>[];
  var checked = 0;
  for (final path in files) {
    final from = _identity(path);
    if (from == null || !from.startsWith('platform:')) continue;
    checked++;
    for (final directive in directivesOf(_read(path))) {
      for (final uri in directive.uris) {
        final target = resolveTarget(path, uri);
        final to = target == null ? null : _identity(target);
        if (to != null && to.startsWith('platform:') && to != from) {
          out.add(Breach('P2', path, 'imports $to'));
        }
      }
    }
  }
  return RuleRun(
    'P2',
    'a platform file imports no other platform',
    checked,
    out,
  );
}

/// Which importers may reach each shared layer (P3).
const _mayImportShared = {
  'linux_kernel': {'platform:linux', 'platform:android'},
  'darwin': {'platform:macos', 'platform:ios'},
  'unix': {
    'platform:linux',
    'platform:android',
    'platform:macos',
    'platform:ios',
    'shared:linux_kernel',
    'shared:darwin',
  },
};

RuleRun _p3(List<String> files) {
  final out = <Breach>[];
  var checked = 0;
  for (final path in files) {
    if (!path.startsWith(_os)) continue;
    checked++;
    final from = _identity(path);
    for (final directive in directivesOf(_read(path))) {
      for (final uri in directive.uris) {
        final target = resolveTarget(path, uri);
        final shared = target == null ? null : _sharedNamed(target);
        if (shared == null || !_mayImportShared.containsKey(shared)) continue;
        if (from == 'shared:$shared') continue;
        if (_mayImportShared[shared]!.contains(from)) continue;
        out.add(
          Breach(
            'P3',
            path,
            'imports shared/$shared from ${from ?? 'outside os/platform'}',
          ),
        );
      }
    }
  }
  return RuleRun(
    'P3',
    'a shared kernel layer is imported only by the platforms that use it',
    checked,
    out,
  );
}

RuleRun _p4(List<String> files) {
  final out = <Breach>[];
  var checked = 0;
  for (final path in files) {
    final from = _identity(path);
    if (from == null || !from.startsWith('shared:')) continue;
    checked++;
    for (final directive in directivesOf(_read(path))) {
      for (final uri in directive.uris) {
        final target = resolveTarget(path, uri);
        final to = target == null ? null : _identity(target);
        if (to != null && to.startsWith('platform:')) {
          out.add(Breach('P4', path, 'imports $to'));
        }
      }
    }
  }
  return RuleRun('P4', 'a shared layer imports no platform', checked, out);
}

/// Where each native name is looked up: the pattern of the name and the
/// folder under os/ that may hold it (P5). Win32 names
/// have no such list, so they are not checked here.
final _symbolHomes = [
  (
    RegExp(r'''['"](flock|open|close|fdopen|fclose|fsync|link|strerror)['"]'''),
    'shared/unix/',
  ),
  (
    RegExp(r'''['"](fcntl|__error|CF[A-Z]\w*|\w*xattr)['"]'''),
    'shared/darwin/',
  ),
  (RegExp(r'''['"](__errno_location)['"]'''), 'platform/linux/'),
  (RegExp(r'''['"](__errno)['"]'''), 'platform/android/'),
  // The lookup and not the bare name, which is also a field of stored records.
  (
    RegExp(
      r'''(?:providesSymbol|lookup\w*(?:<[^;]*?>)?)\(\s*['"](crc32)['"]''',
    ),
    'shared/unix/',
  ),
];

RuleRun _p5(List<String> files) {
  final out = <Breach>[];
  for (final path in files) {
    final source = _read(path);
    for (final (pattern, home) in _symbolHomes) {
      if (path.startsWith('$_os$home')) continue;
      for (final m in pattern.allMatches(source)) {
        out.add(Breach('P5', path, 'looks up ${m.group(1)}'));
      }
    }
  }
  return RuleRun(
    'P5',
    'a native name is looked up only in its own folder',
    files.length,
    out,
  );
}

/// Where native calls may be imported. In lib/ it is behind the switch of the
/// filesystem backend, since the web build must never see `dart:ffi`. In test/
/// it is the folders that test a binding itself: every other test drives the
/// port.
const _nativeCallHomes = [
  _os,
  'test/platform/native/unix_ffi/',
  'test/platform/native/win32_ffi/',
];

RuleRun _p9(List<String> libFiles) {
  final files = [...libFiles, ...dartFilesUnder('test')];
  final out = <Breach>[];
  for (final path in files) {
    if (_nativeCallHomes.any(path.startsWith)) continue;
    for (final directive in directivesOf(_read(path))) {
      for (final uri in directive.uris) {
        if (uri == 'dart:ffi' || uri.startsWith('package:ffi/')) {
          out.add(Breach('P9', path, 'imports $uri'));
        }
      }
    }
  }
  return RuleRun(
    'P9',
    'native calls are imported only under os/ and by the tests of a binding',
    files.length,
    out,
  );
}

final _bareCrc32 = RegExp(r'\bCrc32\(\)');

final _ask = RegExp(r'LoopShare\s*\.\s*due');
final _askedAndAwaited = RegExp(
  r'if \(LoopShare\.due(At)?\((?:[^()]|\([^()]*\))*\) case final turn\?\) '
  r'await turn;',
);

/// Whether every ask of the event loop's share in [source] awaits the turn it is
/// given.
bool asksAwaitTheirTurn(String source) =>
    _ask.allMatches(source).length ==
    _askedAndAwaited.allMatches(source).length;

/// An ask whose turn is not awaited is counted by the law of asks and lets
/// nothing else run.
RuleRun _s4(List<String> files) {
  final out = <Breach>[];
  var checked = 0;
  for (final path in files) {
    final source = _read(path);
    if (!_ask.hasMatch(source)) continue;
    checked++;
    if (!asksAwaitTheirTurn(source)) {
      out.add(
        Breach(
          'S4',
          path,
          'asks in another form than '
              '`if (LoopShare.due() case final turn?) await turn;`',
        ),
      );
    }
  }
  return RuleRun(
    'S4',
    'an ask for a turn of the event loop awaits it, in one form',
    checked,
    out,
  );
}

/// The filesystem store has a sum of the system's own. One that is made without
/// it takes the tables and gives the same value, so nothing else tells.
RuleRun _s3(List<String> files) {
  const home = 'lib/src/backends/file_system/';
  final out = <Breach>[];
  var checked = 0;
  for (final path in files.where((path) => path.startsWith(home))) {
    checked++;
    if (_bareCrc32.hasMatch(_read(path))) {
      out.add(Breach('S3', path, 'makes a Crc32() without the system'));
    }
  }
  return RuleRun(
    'S3',
    'the filesystem store makes a checksum by StoreContext.newCrc32',
    checked,
    out,
  );
}

final _constInt = RegExp(r'\bconst int (\w+)');

/// The `const int`s that are not OS numbers, each with its reason: two retry
/// counts, the byte a lock is taken on, a read's buffer size, the message id of
/// the helper's stop request, and how many bytes one sum is handed.
const _notOsNumbers = {
  '_interruptedTries',
  '_lockedByte',
  '_makeRounds',
  '_readChunk',
  '_openRounds',
  '_streamPiece',
  'directLength',
  'longCallsAtOnce',
  '_stopId',
  '_sumBlock',
};

RuleRun _p6(List<String> files) {
  final out = <Breach>[];
  var checked = 0;
  for (final path in files) {
    if (!path.startsWith(_os) || path.endsWith('_numbers.dart')) continue;
    checked++;
    for (final m in _constInt.allMatches(_read(path))) {
      final name = m.group(1)!;
      if (_notOsNumbers.contains(name)) continue;
      out.add(Breach('P6', path, 'const int $name'));
    }
  }
  return RuleRun(
    'P6',
    'an OS number is declared only in a *_numbers.dart file',
    checked,
    out,
  );
}

/// The names declared at the top of [unit].
Set<String> _topLevelNames(CompilationUnit unit) {
  final names = <String>{};
  for (final declaration in unit.declarations) {
    if (declaration is ClassDeclaration) {
      names.add(declaration.namePart.typeName.lexeme);
    }
    if (declaration is FunctionDeclaration) {
      names.add(declaration.name.lexeme);
    }
    if (declaration is TopLevelVariableDeclaration) {
      for (final v in declaration.variables.variables) {
        names.add(v.name.lexeme);
      }
    }
  }
  return names;
}

/// What a closure handed to `.run(` reaches: `this`, and the private names
/// that are not top-level in its file.
final class _ClosureBody extends RecursiveAstVisitor<void> {
  _ClosureBody(this.topLevel);

  final Set<String> topLevel;
  bool usesThis = false;
  final Set<String> privateNames = {};

  @override
  void visitThisExpression(ThisExpression node) {
    usesThis = true;
    super.visitThisExpression(node);
  }

  @override
  void visitSimpleIdentifier(SimpleIdentifier node) {
    if (node.name.startsWith('_') && !topLevel.contains(node.name)) {
      privateNames.add(node.name);
    }
    super.visitSimpleIdentifier(node);
  }
}

/// The non-static members a class or mixin declares: its methods, getters,
/// setters and fields. A nested class or mixin has its own members.
final class _InstanceMembers extends RecursiveAstVisitor<void> {
  final Set<String> names = {};

  @override
  void visitMethodDeclaration(MethodDeclaration node) {
    if (!node.isStatic) names.add(node.name.lexeme);
  }

  @override
  void visitFieldDeclaration(FieldDeclaration node) {
    if (node.isStatic) return;
    for (final v in node.fields.variables) {
      names.add(v.name.lexeme);
    }
  }

  @override
  void visitClassDeclaration(ClassDeclaration node) {}

  @override
  void visitMixinDeclaration(MixinDeclaration node) {}
}

/// The bare references in a closure body to a member of its enclosing class:
/// a name that is none of the closure's own declarations, and is not the field
/// or method of another object.
final class _BareMemberRefs extends RecursiveAstVisitor<void> {
  _BareMemberRefs(this.members);

  final Set<String> members;
  final Set<String> declared = {};
  final Set<String> refs = {};

  @override
  void visitVariableDeclaration(VariableDeclaration node) {
    declared.add(node.name.lexeme);
    super.visitVariableDeclaration(node);
  }

  @override
  void visitSimpleIdentifier(SimpleIdentifier node) {
    final parent = node.parent;
    if (parent is FormalParameter && parent.name?.lexeme == node.name) {
      declared.add(node.name);
    }
    if (members.contains(node.name) && _isBare(node)) refs.add(node.name);
    super.visitSimpleIdentifier(node);
  }

  bool _isBare(SimpleIdentifier node) {
    final parent = node.parent;
    if (parent is PrefixedIdentifier) return parent.prefix == node;
    if (parent is PropertyAccess) return parent.target == node;
    if (parent is MethodInvocation) {
      if (parent.methodName != node) return true;
      return parent.target == null;
    }
    if (parent is Label) return false;
    if (parent is VariableDeclaration) return parent.name.lexeme != node.name;
    if (parent is FormalParameter) return parent.name?.lexeme != node.name;
    return true;
  }
}

final class _RunClosures extends RecursiveAstVisitor<void> {
  _RunClosures(this.topLevel, this.report);

  final Set<String> topLevel;
  final void Function(String what) report;
  Set<String> _members = {};

  void _within(AstNode node, void Function() visit) {
    final outer = _members;
    final collector = _InstanceMembers();
    node.visitChildren(collector);
    _members = collector.names;
    visit();
    _members = outer;
  }

  @override
  void visitClassDeclaration(ClassDeclaration node) =>
      _within(node, () => super.visitClassDeclaration(node));

  @override
  void visitMixinDeclaration(MixinDeclaration node) =>
      _within(node, () => super.visitMixinDeclaration(node));

  @override
  void visitMethodInvocation(MethodInvocation node) {
    final args = node.argumentList.arguments;
    if (node.methodName.name == 'run' &&
        args.isNotEmpty &&
        args.first is FunctionExpression) {
      final body = _ClosureBody(topLevel);
      args.first.accept(body);
      if (body.usesThis) report('a closure given to run uses this');
      for (final name in body.privateNames.toList()..sort()) {
        report('a closure given to run names $name');
      }
      final refs = _BareMemberRefs(_members);
      args.first.accept(refs);
      final members = refs.refs.difference(refs.declared);
      for (final name in members.toList()..sort()) {
        report('a closure given to run names the member $name without this');
      }
    }
    super.visitMethodInvocation(node);
  }
}

RuleRun _p7(List<String> files) {
  final out = <Breach>[];
  for (final path in files) {
    final unit = _parse(_read(path));
    final scan = _RunClosures(
      _topLevelNames(unit),
      (what) => out.add(Breach('P7', path, what)),
    );
    unit.accept(scan);
  }
  return RuleRun(
    'P7',
    'a closure given to run calls a top-level function and names no field',
    files.length,
    out,
  );
}

/// The names a helper is held by: a parameter or local that is named as the
/// helper is, or whose declared type names `HelperIsolate`.
const _helperNames = {'helperIsolate', '_helperIsolate'};

bool _holdsHelper(String name, String declaration) =>
    _helperNames.contains(name) || declaration.contains('HelperIsolate');

/// The helper-holding names a function declares: its parameters and its locals.
final class _HelperDeclarations extends RecursiveAstVisitor<void> {
  final Set<String> names = {};

  @override
  void visitFormalParameterList(FormalParameterList node) {
    for (final parameter in node.parameters) {
      final name = parameter.name?.lexeme;
      if (name != null && _holdsHelper(name, parameter.toSource())) {
        names.add(name);
      }
    }
    super.visitFormalParameterList(node);
  }

  @override
  void visitVariableDeclaration(VariableDeclaration node) {
    final name = node.name.lexeme;
    final declared = node.parent?.parent?.toSource() ?? '';
    if (_holdsHelper(name, declared)) names.add(name);
    super.visitVariableDeclaration(node);
  }
}

/// The names of a function that give a closure literal to `run` while a closure
/// of the same function names the helper. The closure given to run shares the
/// context of the function it is written in, and the context of a closure is
/// every variable of its scope, not only the names its body uses: so the helper
/// would be sent with the closure, and the message fails with it unsendable.
final class _HelperCaptures extends RecursiveAstVisitor<void> {
  _HelperCaptures(this.report);

  final void Function(String what) report;

  @override
  void visitFunctionDeclaration(FunctionDeclaration node) {
    _check(node);
    super.visitFunctionDeclaration(node);
  }

  @override
  void visitMethodDeclaration(MethodDeclaration node) {
    _check(node);
    super.visitMethodDeclaration(node);
  }

  void _check(AstNode function) {
    final declarations = _HelperDeclarations();
    function.accept(declarations);
    if (declarations.names.isEmpty) return;
    final gives = _RunLiterals();
    function.accept(gives);
    if (!gives.found) return;
    final closures = _Closures();
    function.accept(closures);
    for (final closure in closures.found) {
      final names = _NamesIn();
      closure.accept(names);
      for (final name
          in names.found.intersection(declarations.names).toList()..sort()) {
        report(
          'a function gives a closure to run and a closure of it names $name: '
          'the closure given to run shares the context, and sending it would '
          'send the helper too',
        );
      }
    }
  }
}

/// Whether a function gives a closure literal to `run`.
final class _RunLiterals extends RecursiveAstVisitor<void> {
  bool found = false;

  @override
  void visitMethodInvocation(MethodInvocation node) {
    final args = node.argumentList.arguments;
    if (node.methodName.name == 'run' &&
        args.isNotEmpty &&
        args.first is FunctionExpression) {
      found = true;
    }
    super.visitMethodInvocation(node);
  }
}

/// Every closure written in a function, the closures given to run among them.
final class _Closures extends RecursiveAstVisitor<void> {
  final List<FunctionExpression> found = [];

  @override
  void visitFunctionExpression(FunctionExpression node) {
    // A declared function's own signature and body are a FunctionExpression
    // under the declaration: that is not a closure written in the function.
    if (node.parent is! FunctionDeclaration) found.add(node);
    super.visitFunctionExpression(node);
  }
}

/// The names a closure's body uses.
final class _NamesIn extends RecursiveAstVisitor<void> {
  final Set<String> found = {};

  @override
  void visitSimpleIdentifier(SimpleIdentifier node) {
    found.add(node.name);
    super.visitSimpleIdentifier(node);
  }
}

RuleRun _p7b(List<String> files) {
  final out = <Breach>[];
  for (final path in files) {
    final unit = _parse(_read(path));
    unit.accept(_HelperCaptures((what) => out.add(Breach('P7b', path, what))));
  }
  return RuleRun(
    'P7b',
    'a closure given to run shares no context with a helper the function holds',
    files.length,
    out,
  );
}

RuleRun _p8(List<String> files) {
  const iface = '${_os}file_system_os.dart';
  final out = <Breach>[];
  final present = files.contains(iface);
  if (present) {
    for (final directive in directivesOf(_read(iface))) {
      for (final uri in directive.uris) {
        final target = resolveTarget(iface, uri);
        if (target != null && target.startsWith(_os)) {
          out.add(Breach('P8', iface, 'imports $target'));
        }
      }
    }
  }
  return RuleRun(
    'P8',
    'the port interface imports no file under os/',
    present ? 1 : 0,
    out,
  );
}

final _storeFile = RegExp(
  r'^lib/src/backends/[^/]+/(?:[^/]+/)*store/[^/]+\.dart$',
);

RuleRun _s1(List<String> files) {
  final out = <Breach>[];
  var checked = 0;
  for (final path in files.where(_storeFile.hasMatch)) {
    checked++;
    for (final directive in directivesOf(_read(path))) {
      for (final uri in directive.uris) {
        final target = resolveTarget(path, uri);
        if (target != null && target.endsWith('/helper_isolate.dart')) {
          out.add(Breach('S1', path, 'imports helper_isolate.dart'));
        }
      }
    }
  }
  return RuleRun(
    'S1',
    'no part under store/ imports helper_isolate.dart',
    checked,
    out,
  );
}

const _mayLock = {
  'commit_gate.dart',
  'commit_clock.dart',
  'owners.dart',
  'volume_folders.dart',
};
final _lockFile = RegExp(r'\b(?:lockFile|openLockFile)\(');

RuleRun _s2(List<String> files) {
  final out = <Breach>[];
  var checked = 0;
  for (final path in files.where(_storeFile.hasMatch)) {
    checked++;
    if (_mayLock.contains(_basename(path))) continue;
    for (final _ in _lockFile.allMatches(_read(path))) {
      out.add(Breach('S2', path, 'calls lockFile'));
    }
  }
  return RuleRun(
    'S2',
    'lockFile is called from the lock owners under store/ only',
    checked,
    out,
  );
}

/// What a file does with a lock that may let it go early, or make it fail to
/// compile.
final class _LockHolders extends RecursiveAstVisitor<void> {
  _LockHolders(CompilationUnit unit) {
    for (final declaration in unit.declarations.whereType<ClassDeclaration>()) {
      final implemented = declaration.implementsClause?.interfaces ?? [];
      final names = {for (final type in implemented) type.name.lexeme};
      final name = declaration.namePart.typeName.lexeme;
      if (names.contains('StoreLock')) {
        _locks.add(name);
        for (final field
            in declaration.body.members.whereType<FieldDeclaration>()) {
          _behindLocks.add(field.fields.type?.toSource() ?? '');
        }
      }
      if (names.contains('StoreLock') || names.contains('Finalizable')) {
        _finalizable.add(name);
      }
    }
  }

  final Set<String> _locks = {};

  /// The types of what a lock holds: a lock leads to it, so it lives as long.
  final Set<String> _behindLocks = {};
  final Set<String> _finalizable = {};
  final List<String> breaches = [];

  @override
  void visitClassDeclaration(ClassDeclaration node) {
    final name = node.namePart.typeName.lexeme;
    final source = node.toSource();
    if (_finalizable.contains(name) &&
        RegExp('\\bconst $name(\\.\\w+)?\\(').hasMatch(source)) {
      breaches.add('$name is Finalizable and has a constant constructor');
    }
    super.visitClassDeclaration(node);
  }

  @override
  void visitFieldDeclaration(FieldDeclaration node) {
    // A field that holds a function which answers a lock holds no lock.
    final held = node.fields.type;
    final type = held is GenericFunctionType ? '' : held?.toSource() ?? '';
    if (RegExp(r'\bStoreLock\b').hasMatch(type)) {
      final file = node.root.toSource();
      for (final field in node.fields.variables) {
        final name = field.name.lexeme;
        // The release may go through a local variable that took the field.
        final names = {
          name,
          for (final m in RegExp(
            '\\b(\\w+) = (?:this\\.)?$name;',
          ).allMatches(file))
            m.group(1)!,
        };
        if (!names.any(
          (n) => RegExp('\\b$n[?!]?\\.release\\(\\)').hasMatch(file),
        )) {
          breaches.add('$name holds a lock and nothing here releases it');
        }
      }
    }
    super.visitFieldDeclaration(node);
  }

  @override
  void visitMethodInvocation(MethodInvocation node) {
    super.visitMethodInvocation(node);
    if (node.methodName.name != 'attach' ||
        !node.root.toSource().contains('NativeFinalizer')) {
      return;
    }
    final value = node.argumentList.arguments.first.toSource();
    final body = node.thisOrAncestorOfType<FunctionBody>()?.toSource() ?? '';
    final made = RegExp('\\b$value = (\\w+)(?:\\.\\w+)?\\(')
        .firstMatch(body)
        ?.group(1);
    // An open file that is locked many times is what its locks hold.
    final leads =
        _locks.contains(made) ||
        (_finalizable.contains(made) && _behindLocks.contains(made));
    if (!leads || !RegExp('\\breturn $value;').hasMatch(body)) {
      breaches.add('attaches $value, which is not the lock it returns');
    }
  }
}

/// How [source], a file of the filesystem backend, may lose a lock that is
/// held: a finalizer on an object other than the lock its caller gets or the
/// open file that its locks hold, a field
/// that holds a lock nothing in the file releases (the compiler drops a field
/// nobody reads, and the collector then closes the lock), or a constant
/// constructor of a `Finalizable` class, which an incremental build refuses.
List<String> lockBreaches(String source) {
  final unit = _parse(source);
  final holders = _LockHolders(unit);
  unit.accept(holders);
  return holders.breaches;
}

RuleRun _s5(List<String> files) {
  final backend = [
    for (final path in files)
      if (path.startsWith('lib/src/backends/file_system/')) path,
  ];
  return RuleRun(
    'S5',
    'a lock is finalized as itself, and a field that holds one is released',
    backend.length,
    [
      for (final path in backend)
        for (final what in lockBreaches(_read(path))) Breach('S5', path, what),
    ],
  );
}

/// Every function declared in a file, with its name, parameters and return.
final class _TransactionFns extends RecursiveAstVisitor<void> {
  _TransactionFns(this.report);

  final void Function(String what) report;
  static final _transaction = RegExp(r'Transaction\b');

  void _check(
    String name,
    FormalParameterList? parameters,
    FunctionBody body,
    TypeAnnotation? returnType,
  ) {
    final takes =
        parameters != null &&
        parameters.parameters.any((p) => _transaction.hasMatch(p.toSource()));
    if (!takes) return;
    final returnsFuture = returnType?.toSource().contains('Future') ?? false;
    if (body.isAsynchronous || returnsFuture) {
      report('$name takes a transaction and is async or returns a Future');
    }
  }

  @override
  void visitMethodDeclaration(MethodDeclaration node) {
    _check(node.name.lexeme, node.parameters, node.body, node.returnType);
    super.visitMethodDeclaration(node);
  }

  @override
  void visitFunctionDeclaration(FunctionDeclaration node) {
    final function = node.functionExpression;
    _check(
      node.name.lexeme,
      function.parameters,
      function.body,
      node.returnType,
    );
    super.visitFunctionDeclaration(node);
  }
}

RuleRun _i1(List<String> files) {
  final out = <Breach>[];
  var checked = 0;
  for (final path in files.where(
    (p) => p.startsWith('lib/src/backends/indexed_db/'),
  )) {
    checked++;
    _parse(_read(path))
        .accept(_TransactionFns((what) => out.add(Breach('I1', path, what))));
  }
  return RuleRun(
    'I1',
    'under indexed_db/, a function that takes a transaction is synchronous',
    checked,
    out,
  );
}

RuleRun _c1(List<String> files) {
  final switchOf = RegExp(r'^(.*)_(io|web|unsupported)\.dart$');
  final banned = RegExp(r'_(stub|native)\.dart$');
  final directives = {
    for (final path in files) path: directivesOf(_read(path)),
  };
  final out = <Breach>[];
  for (final path in files) {
    if (banned.hasMatch(path)) {
      out.add(Breach('C1', path, 'is named *_stub.dart or *_native.dart'));
    }
    final match = switchOf.firstMatch(path);
    if (match == null) continue;
    final switchFile = '${match.group(1)}.dart';
    for (final importer in files) {
      if (importer == path || importer == switchFile) continue;
      for (final directive in directives[importer]!) {
        for (final uri in directive.uris) {
          if (resolveTarget(importer, uri) != path) continue;
          out.add(
            Breach(
              'C1',
              importer,
              'imports ${_basename(path)}; its switch is ${_basename(switchFile)}',
            ),
          );
        }
      }
    }
  }
  return RuleRun(
    'C1',
    'a platform file is imported only by its switch; no _stub or _native name',
    files.length,
    out,
  );
}

/// The lines of [source] that are not `///` doc lines.
int nonDocLines(String source) => const LineSplitter()
    .convert(source)
    .where((line) => !line.trimLeft().startsWith('///'))
    .length;

RuleRun _size(List<String> files) {
  final out = <Breach>[];
  var checked = 0;
  for (final path in files.where((p) => p.startsWith(_src))) {
    if (path == _vectorText) continue;
    checked++;
    final lines = nonDocLines(_read(path));
    if (lines > _sizeLimit) {
      out.add(Breach('SIZE', path, 'non-doc lines', lines));
    }
  }
  return RuleRun(
    'SIZE',
    'no file of lib/src has more than 600 lines that are not doc lines',
    checked,
    out,
  );
}

final _lawFile = RegExp(r'^lib/src/testing/(?:[^/]+/)*[^/]+_law\.dart$');

/// What is wrong with a law file: it holds one `void xLaw(Suite s, …)`.
String? _lawProblem(CompilationUnit unit) {
  final declarations = unit.declarations;
  if (declarations.length != 1 || declarations.single is! FunctionDeclaration) {
    return 'holds other than one function';
  }
  final function = declarations.single as FunctionDeclaration;
  final name = function.name.lexeme;
  final parameters = function.functionExpression.parameters?.parameters;
  if (!name.endsWith('Law')) return '$name does not end in Law';
  if (function.returnType?.toSource() != 'void') {
    return '$name does not return void';
  }
  if (parameters == null ||
      parameters.isEmpty ||
      !parameters.first.toSource().startsWith('Suite ')) {
    return '$name does not take a Suite first';
  }
  return null;
}

RuleRun _t1(List<String> files) {
  final out = <Breach>[];
  var checked = 0;
  for (final path in files.where(_lawFile.hasMatch)) {
    checked++;
    final problem = _lawProblem(_parse(_read(path)));
    if (problem != null) out.add(Breach('T1', path, problem));
  }
  return RuleRun(
    'T1',
    'a law file exports one function, void xLaw(Suite s, …)',
    checked,
    out,
  );
}

const _limitHome = '${_os}shared/dart_io/call_limit.dart';
final _limitNumber = RegExp(r'\b(directLength|longCallsAtOnce)\b');

/// The numbers of the call limit that the code of [source] names. A comment may
/// name them.
List<String> limitNumbersIn(String source) => [
  if (_limitNumber.hasMatch(source))
    for (final m in _limitNumber.allMatches(_parse(source).toSource()))
      m.group(1)!,
];

RuleRun _p10(List<String> files) {
  final out = <Breach>[];
  for (final path in files) {
    if (path == _limitHome) continue;
    for (final name in limitNumbersIn(_read(path))) {
      out.add(Breach('P10', path, 'reads $name'));
    }
  }
  return RuleRun(
    'P10',
    'the numbers of the call limit are read in call_limit.dart alone',
    files.length,
    out,
  );
}

RuleRun _t2(List<String> files) {
  const kit = 'lib/src/testing/kit/';
  final out = <Breach>[];
  var checked = 0;
  for (final path in files.where((p) => p.startsWith(kit))) {
    checked++;
    for (final directive in directivesOf(_read(path))) {
      for (final uri in directive.uris) {
        final target = resolveTarget(path, uri);
        if (target == null) continue;
        if (target.startsWith('lib/src/backends/') ||
            target.startsWith('lib/src/decorators/') ||
            target.startsWith('lib/src/cellar/')) {
          out.add(Breach('T2', path, 'imports $target'));
        }
      }
    }
  }
  return RuleRun(
    'T2',
    'the kit imports no backend and no cellar/',
    checked,
    out,
  );
}

RuleRun _t3(List<String> files) {
  final out = <Breach>[];
  var checked = 0;
  for (final path in files.where((p) => p.startsWith(_src))) {
    if (path.startsWith('lib/src/testing/')) continue;
    checked++;
    for (final directive in directivesOf(_read(path))) {
      for (final uri in directive.uris) {
        final target = resolveTarget(path, uri);
        if (target != null && target.startsWith('lib/src/testing/')) {
          out.add(Breach('T3', path, 'imports $target'));
        }
      }
    }
  }
  return RuleRun(
    'T3',
    'nothing under lib/src outside testing/ imports testing/',
    checked,
    out,
  );
}

/// Every rule, run over the `lib/` files of the tree at the working directory.
List<RuleRun> runLayoutRules() {
  final files = libDartFiles();
  return [
    _l1(files),
    _p1(files),
    _p2(files),
    _p3(files),
    _p4(files),
    _p5(files),
    _p6(files),
    _p7(files),
    _p7b(files),
    _p8(files),
    _p9(files),
    _p10(files),
    _s1(files),
    _s2(files),
    _s3(files),
    _s4(files),
    _s5(files),
    _i1(files),
    _c1(files),
    _size(files),
    _t1(files),
    _t2(files),
    _t3(files),
  ];
}
