import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';

/// Every `.dart` file under `lib/`, with forward slashes, sorted.
List<String> libDartFiles() => dartFilesUnder('lib');

/// Every `.dart` file under [root], with forward slashes, sorted.
List<String> dartFilesUnder(String root) =>
    Directory(root)
        .listSync(recursive: true)
        .whereType<File>()
        .map((f) => f.path.replaceAll(r'\', '/'))
        .where((p) => p.endsWith('.dart') && !p.contains('/.dart_tool/'))
        .toList()
      ..sort();

/// One `import`, `export` or `part` of a file, read from its parse tree.
/// [uris] holds the directive's own URI and, for a conditional import or
/// export, the URI of each alternative after it.
final class FileDirective {
  const FileDirective(this.kind, this.line, this.uris);

  /// `import`, `export` or `part`.
  final String kind;

  /// The line where the directive starts, 1-based.
  final int line;

  /// The URIs the directive names, as written.
  final List<String> uris;
}

/// The directives of [source], read from its parse tree, so a directive that
/// spans lines and every conditional alternative are seen.
List<FileDirective> directivesOf(String source) {
  final unit = parseString(content: source, throwIfDiagnostics: false).unit;
  final out = <FileDirective>[];
  for (final directive in unit.directives) {
    final line = unit.lineInfo.getLocation(directive.offset).lineNumber;
    if (directive is ImportDirective) {
      out.add(
        FileDirective(
          'import',
          line,
          _uris(directive.uri, directive.configurations),
        ),
      );
    } else if (directive is ExportDirective) {
      out.add(
        FileDirective(
          'export',
          line,
          _uris(directive.uri, directive.configurations),
        ),
      );
    } else if (directive is PartDirective) {
      out.add(FileDirective('part', line, [directive.uri.stringValue ?? '']));
    }
  }
  return out;
}

List<String> _uris(StringLiteral uri, List<Configuration> configurations) => [
  uri.stringValue ?? '',
  for (final c in configurations) c.uri.stringValue ?? '',
];

/// [path] with its `.` and `..` parts resolved.
String normalizePath(String path) {
  final out = <String>[];
  for (final part in path.split('/')) {
    if (part.isEmpty || part == '.') continue;
    if (part == '..') {
      if (out.isNotEmpty) out.removeLast();
    } else {
      out.add(part);
    }
  }
  return out.join('/');
}

/// The `lib/` path the URI [uri], written in the file [from], names; null for
/// a `dart:` library or a package other than this one.
String? resolveTarget(String from, String uri) {
  if (uri.startsWith('package:cellar/')) {
    return 'lib/${uri.substring('package:cellar/'.length)}';
  }
  if (uri.contains(':')) return null;
  final dir = from.substring(0, from.lastIndexOf('/'));
  return normalizePath('$dir/$uri');
}
