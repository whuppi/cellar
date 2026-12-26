// vm-only: reads every conditional import and export under lib/ with dart:io,
// and checks that each variant of a conditional pair has the same public API
// as the default file the directive names first.
//
// The invariant is the public one: a caller's code compiles on every platform
// only when the names the public libraries export, through each conditional
// pair, are the same on each platform. So for each pair the guard takes the
// names that the files directly under lib/ export through it, honouring
// `show` and `hide` at every hop, and compares each of those names in every
// half: a class's header, constructors, methods, getters, setters and fields
// (static included), with their parameter and return types. A name that no
// public library exports is not compared, so a test seam that only the native
// half declares is legal while no public library exports it. The parser reads
// the declarations from source: it does not resolve types, so a type that is
// spelled differently in two files counts as a difference.
@TestOn('vm')
library;

import 'dart:io';

import 'package:test/test.dart';

/// One conditional directive: the default file, then each alternative, as
/// paths on disk.
typedef _Pair = ({String directive, List<String> files});

/// `import|export 'default' if (dart.library.x) 'alt' ...;`, across lines.
final _directive = RegExp(
  r"(?:import|export)\s+'([^']+)'((?:\s+if\s*\(dart\.library\.\w+\)\s*'[^']+')+)\s*;",
);

/// One `if (dart.library.x) 'path'` alternative of a directive.
final _alternative = RegExp(r"if\s*\(dart\.library\.\w+\)\s*'([^']+)'");

/// Every `dart.library` mention in a file: each must sit in a directive.
final _libraryTest = RegExp(r'dart\.library\.');

/// The conditional pairs of every file under [lib], found from their
/// directives. A path in a directive is relative to the file holding it.
List<_Pair> _pairs(Directory lib) {
  final pairs = <_Pair>[];
  for (final file in _dartFiles(lib)) {
    final text = file.readAsStringSync();
    for (final match in _directive.allMatches(text)) {
      final folder = file.parent.path;
      final files = [
        match.group(1)!,
        for (final alt in _alternative.allMatches(match.group(2)!))
          alt.group(1)!,
      ].map((path) => '$folder/$path').toList();
      pairs.add((
        directive: '${file.path}: ${match.group(0)!.trim()}',
        files: files,
      ));
    }
  }
  return pairs;
}

Iterable<File> _dartFiles(Directory lib) sync* {
  for (final entity in lib.listSync(recursive: true)) {
    if (entity is File && entity.path.endsWith('.dart')) yield entity;
  }
}

/// The lines of [source] with `//` comments cut. A comment-only line is
/// empty, so a brace in a comment counts nowhere.
List<String> _code(String source) => [
  for (final line in source.split('\n'))
    line.trimLeft().startsWith('//')
        ? ''
        : line.replaceFirst(RegExp(r'\s+//.*$'), ''),
];

/// The declaration header from line [start], column [from], up to its first
/// stop at bracket depth zero: `{`, `;`, `:` (a constructor's initializers)
/// or `=` (a value or an arrow; `=>` included). Spans lines.
String _header(List<String> lines, int start, int from) {
  final out = StringBuffer();
  var depth = 0;
  for (var i = start; i < lines.length; i++) {
    final line = lines[i];
    for (var j = i == start ? from : 0; j < line.length; j++) {
      final ch = line[j];
      if (depth == 0 && (ch == '{' || ch == ';' || ch == ':' || ch == '=')) {
        return out.toString();
      }
      if (ch == '(' || ch == '[' || ch == '{') depth++;
      if (ch == ')' || ch == ']' || ch == '}') depth--;
      out.write(ch);
    }
    out.write(' ');
  }
  return out.toString();
}

/// A header with the words that do not change its API removed (`async`,
/// `sync*`), and every whitespace character, so layout never differs.
String _normal(String header) => header
    .replaceAll(RegExp(r'\b(?:async|sync)\*?(?!\w)'), ' ')
    // An initializing formal `this._x` is the parameter `x`.
    .replaceAll(RegExp(r'\b(?:this|super)\._(?=\w)'), '')
    .replaceAll(RegExp(r'\b(?:this|super)\.'), '')
    .replaceAll(RegExp(r'\s+'), '')
    .replaceAll(RegExp(r',(?=[)\]}])'), '');

/// The type a property declares, with `static` kept: a getter and a `final`
/// field read the same way, so both key as `prop:name` with this value.
String _propertyValue(String header, String name) {
  final stripped = header
      .replaceAll(RegExp(r'\b(?:late|final|const|get)\s+'), '')
      .replaceFirst(RegExp(r'\s+' + name + r'\s*$'), '');
  final isStatic = RegExp(r'^\s*static\b').hasMatch(stripped);
  return '${isStatic ? 'static ' : ''}${_normal(stripped.replaceFirst(RegExp(r'^\s*static\s+'), ''))}';
}

/// The public members of the class [name], keyed by member: a constructor by
/// its name (`Class`, or `Class.named`), a method or field by its name, a
/// getter as `get:name`, a setter as `set:name`.
Map<String, String> _members(
  List<String> lines,
  int start,
  int end,
  String name,
) {
  final members = <String, String>{};
  for (var j = start + 1; j < end; j++) {
    final line = lines[j];
    if (!line.startsWith('  ') || line.startsWith('   ')) continue;
    if (line.length < 3 || !RegExp(r'[A-Za-z_]').hasMatch(line[2])) continue;
    final raw = _header(lines, j, 2).trim();
    final key = _memberKey(name, raw);
    if (key == null) continue;
    if (key.startsWith('prop:')) {
      final label = key.substring('prop:'.length);
      members[key] = _propertyValue(raw, label);
    } else {
      members[key] = _normal(raw);
    }
  }
  return members;
}

/// The key of a class member declared as [raw], or null when it is private.
String? _memberKey(String className, String raw) {
  final constructor = RegExp(
    '^(?:factory\\s+)?(?:const\\s+)?$className(?:\\.(\\w+))?\\s*\$',
  ).firstMatch(raw.split('(').first.trim());
  if (constructor != null && raw.contains('(')) {
    final named = constructor.group(1);
    if (named != null && named.startsWith('_')) return null;
    return named == null ? className : '$className.$named';
  }
  final getter = RegExp(r'\bget\s+(\w+)\s*$').firstMatch(raw);
  if (getter != null) {
    return getter.group(1)!.startsWith('_') ? null : 'prop:${getter.group(1)}';
  }
  final setter = RegExp(r'\bset\s+(\w+)\s*\(').firstMatch(raw);
  if (setter != null) {
    return setter.group(1)!.startsWith('_') ? null : 'set:${setter.group(1)}';
  }
  final isField =
      !raw.contains('(') ||
      RegExp(r'^(?:static\s+)?(?:late\s+)?(?:final|const)\s').hasMatch(raw);
  if (isField) {
    final field = RegExp(r'(\w+)\s*$').firstMatch(raw)?.group(1);
    if (field == null || field.startsWith('_')) return null;
    final isProperty = RegExp(r'\b(?:final|const)\b').hasMatch(raw);
    return isProperty ? 'prop:$field' : field;
  }
  final method = _callName(raw);
  if (method == null || method.startsWith('_')) return null;
  return method;
}

/// The name a declaration header [raw] of a function or method gives: the
/// identifier before its first parameter list. A function-typed return type
/// (`void Function(E) name(...)`) has a parameter list of its own, skipped.
String? _callName(String raw) {
  var from = 0;
  while (true) {
    final open = raw.indexOf('(', from);
    if (open < 0) return null;
    final prefix = raw.substring(from, open).trim();
    if (prefix.endsWith('Function')) {
      var depth = 0;
      var close = open;
      for (; close < raw.length; close++) {
        if (raw[close] == '(') depth++;
        if (raw[close] == ')') {
          depth--;
          if (depth == 0) break;
        }
      }
      from = close + 1;
      continue;
    }
    return RegExp(r'([A-Za-z_]\w*)(?:<[^>]*>)?$').firstMatch(prefix)?.group(1);
  }
}

/// The public API of a source file: every public top-level class, enum, mixin,
/// typedef, function and variable, and every public member of each class,
/// keyed as the members of [_members] are, prefixed with the class name.
/// A top-level declaration's value is its normalised header.
Map<String, String> _api(String source) {
  final lines = _code(source);
  final api = <String, String>{};
  for (var i = 0; i < lines.length; i++) {
    final line = lines[i];
    // A declaration starts in column one with a letter or an underscore: a
    // line that opens with a bracket continues an earlier one.
    if (line.isEmpty || !RegExp(r'[A-Za-z_]').hasMatch(line[0])) continue;
    if (line.startsWith('import') || line.startsWith('export')) continue;
    if (line.startsWith('part') || line.startsWith('library')) continue;
    final raw = _header(lines, i, 0).trim();
    final kind = RegExp(
      r'^(?:(?:abstract|final|base|sealed|interface|external|mixin|static)\s+)*(class|enum|mixin|typedef|extension\s+type|extension)\s+([A-Za-z_]\w*)',
    ).firstMatch(raw);
    if (kind != null) {
      final name = kind.group(2)!;
      if (name.startsWith('_')) continue;
      api['${kind.group(1)} $name'] = _normal(raw);
      if (kind.group(1) == 'class') {
        var end = i;
        var depth = 0;
        var opened = false;
        for (var k = i; k < lines.length; k++) {
          for (final ch in lines[k].split('')) {
            if (ch == '{') {
              depth++;
              opened = true;
            } else if (ch == '}') {
              depth--;
            }
          }
          if (opened && depth == 0) {
            end = k;
            break;
          }
        }
        for (final entry in _members(lines, i, end, name).entries) {
          api['$name.${entry.key}'] = entry.value;
        }
      }
      continue;
    }
    final name = raw.contains('(')
        ? _callName(raw)
        : RegExp(r'(\w+)\s*$').firstMatch(raw)?.group(1);
    if (name == null || name.startsWith('_')) continue;
    api['top $name'] = _normal(raw);
  }
  return api;
}

/// Every place the variant's API differs from the default's, one line each.
List<String> _differences(
  Map<String, String> base,
  Map<String, String> variant,
) {
  final found = <String>[];
  for (final key in {...base.keys, ...variant.keys}) {
    final b = base[key];
    final v = variant[key];
    if (b == null) {
      found.add('$key: only in the variant: $v');
    } else if (v == null) {
      found.add('$key: missing in the variant (default: $b)');
    } else if (b != v) {
      found.add('$key: default $b, variant $v');
    }
  }
  found.sort();
  return found;
}

/// One `export` directive: its targets (the default file, then each `if`
/// alternative), and the names its `show` keeps or its `hide` drops.
typedef _Export = ({List<String> targets, Set<String>? show, Set<String> hide});

/// `export 'default' [if (dart.library.x) 'alt' ...] [show|hide names];`,
/// across lines.
final _exportDirective = RegExp(
  r"export\s+'([^']+)'((?:\s+if\s*\(dart\.library\.\w+\)\s*'[^']+')*)\s*(?:(show|hide)\s+([^;]+))?;",
);

/// The names of a `show` or `hide` list.
Set<String> _names(String list) => {
  for (final name in list.split(','))
    if (name.trim().isNotEmpty) name.trim(),
};

final _apiCache = <String, Map<String, String>>{};

/// [_api] of the file at [path], read once.
Map<String, String> _apiOf(String path) =>
    _apiCache.putIfAbsent(path, () => _api(File(path).readAsStringSync()));

/// The export directives of the file at [path]; paths are relative to its
/// folder, as the directives write them.
List<_Export> _exportsOf(String path) {
  final folder = File(path).parent.path;
  final text = _code(File(path).readAsStringSync()).join('\n');
  return [
    for (final match in _exportDirective.allMatches(text))
      (
        targets: [
          match.group(1)!,
          for (final alt in _alternative.allMatches(match.group(2)!))
            alt.group(1)!,
        ].map((path) => '$folder/$path').toList(),
        show: match.group(3) == 'show' ? _names(match.group(4)!) : null,
        hide: match.group(3) == 'hide'
            ? _names(match.group(4)!)
            : const <String>{},
      ),
  ];
}

/// The top-level public names a file declares: `Foo` for a class, function,
/// variable or typedef.
Set<String> _topNames(String path) => {
  for (final key in _apiOf(path).keys)
    if (!key.contains('.')) key.split(' ').last,
};

/// The public names a file reaches from [path]: the ones it declares and the
/// ones its exports pass on, kept to [allowed] (null keeps every name).
Set<String> _reached(String path, Set<String>? allowed) {
  bool keeps(String name) => allowed == null || allowed.contains(name);
  final out = {
    for (final name in _topNames(path))
      if (keeps(name)) name,
  };
  for (final export in _exportsOf(path)) {
    final Set<String>? through = export.show == null
        ? allowed
        : allowed == null
        ? export.show
        : export.show!.intersection(allowed);
    final via = <String>{};
    for (final target in export.targets) {
      via.addAll(_reached(target, through));
    }
    out.addAll(via.difference(export.hide));
  }
  return out;
}

/// Every name the public libraries (the files directly under [lib]) export.
Set<String> _publicNames(Directory lib) => {
  for (final file in lib.listSync().whereType<File>())
    if (file.path.endsWith('.dart')) ..._reached(file.path, null),
};

/// The owner of an API key: the class of a member key, or the name of a
/// top-level key.
String _owner(String key) => key.contains('.')
    ? key.substring(0, key.indexOf('.'))
    : key.split(' ').last;

/// [api] restricted to the names in [names].
Map<String, String> _restrict(Map<String, String> api, Set<String> names) => {
  for (final entry in api.entries)
    if (names.contains(_owner(entry.key))) entry.key: entry.value,
};

void main() {
  final lib = Directory('lib');
  final pairs = _pairs(lib);
  final publicNames = _publicNames(lib);

  test('the directives account for every dart.library mention under lib', () {
    var mentions = 0;
    for (final file in _dartFiles(lib)) {
      mentions += _libraryTest.allMatches(file.readAsStringSync()).length;
    }
    final alternatives = pairs.fold<int>(
      0,
      (n, pair) => n + pair.files.length - 1,
    );
    expect(
      alternatives,
      mentions,
      reason: 'a conditional directive the pattern does not read',
    );
  });

  test('the known pairs are found', () {
    final files = [for (final pair in pairs) ...pair.files];
    expect(
      files,
      containsAll([
        'lib/src/backends/indexed_db/indexed_db_backend_unsupported.dart',
        'lib/src/backends/indexed_db/indexed_db_backend_web.dart',
        'lib/src/backends/file_system/file_system_backend_unsupported.dart',
        'lib/src/backends/file_system/file_system_backend_io.dart',
        'lib/src/cellar/default_backend/default_backend_io.dart',
        'lib/src/cellar/default_backend/default_backend_web.dart',
        'lib/src/foundation/chunk_buffer/chunk_buffer_io.dart',
        'lib/src/foundation/chunk_buffer/chunk_buffer_web.dart',
        'lib/src/foundation/event_loop/event_loop_io.dart',
        'lib/src/foundation/event_loop/event_loop_web.dart',
        'lib/src/foundation/monotonic/monotonic_io.dart',
        'lib/src/foundation/monotonic/monotonic_web.dart',
      ]),
    );
  });

  test(
    'the parser reads the members the IndexedDB web class is known to have',
    () {
      final api = _api(
        File('lib/src/backends/indexed_db/indexed_db_backend_web.dart')
            .readAsStringSync(),
      );
      expect(
        api.keys,
        containsAll([
          'class IndexedDbBackend',
          'IndexedDbBackend.IndexedDbBackend',
          'IndexedDbBackend.dispose',
          'IndexedDbBackend.replaceMetadata',
          'IndexedDbBackend.prop:disposeLabel',
          'IndexedDbBackend.prop:capabilities',
        ]),
      );
    },
  );

  test('a return type, a named argument, a default value and a parameter type '
      'each count as a difference', () {
    const base = '''
class K {
  int size(String key, {bool flag = false}) => 0;
}
''';
    final variants = {
      'return type': base.replaceFirst('int size', 'Future<int> size'),
      'named argument': base.replaceFirst(
        '{bool flag',
        '{bool flag2 = false, bool flag',
      ),
      'default value': base.replaceFirst('flag = false', 'flag = true'),
      'parameter type': base.replaceFirst('String key', 'Object key'),
    };
    for (final entry in variants.entries) {
      expect(
        _differences(_api(base), _api(entry.value)),
        isNotEmpty,
        reason: 'a ${entry.key} change must be a difference',
      );
    }
  });

  test('the public libraries export the names the backends are known by', () {
    expect(
      publicNames,
      containsAll(['FileSystemBackend', 'IndexedDbBackend', 'Cellar']),
      reason: 'a public library that stopped exporting a name the guard reads',
    );
  });

  test(
    'no public library exports the test seam of the file system backend',
    () {
      expect(
        publicNames,
        isNot(contains('fileSystemBackendWithSeams')),
        reason:
            'the seam is for the VM tests only: it is reached by its src path',
      );
    },
  );

  for (final pair in pairs) {
    final base = pair.files.first;
    final declared = {for (final file in pair.files) ..._topNames(file)};
    // A pair a public library exports is compared on the names it exports; a
    // pair none exports is a seam of its own, compared on what it declares.
    final exported = declared.intersection(publicNames);
    final names = exported.isNotEmpty ? exported : declared;
    for (final variant in pair.files.skip(1)) {
      test('$variant has the public API of $base, for the public names', () {
        final baseApi = _restrict(_apiOf(base), names);
        final variantApi = _restrict(_apiOf(variant), names);
        expect(
          names,
          isNotEmpty,
          reason: 'the pair exports no public name: ${pair.directive}',
        );
        expect(
          _differences(baseApi, variantApi),
          isEmpty,
          reason: 'directive: ${pair.directive}',
        );
      });
    }
  }
}
