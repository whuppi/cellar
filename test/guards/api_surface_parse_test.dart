// The public surface a guard reads from a library's source. A named field
// formal `this._x` is the public parameter `x`; a positional one has no public
// name, so it is not in the surface.
library;

import 'dart:io';

import 'package:test/test.dart';

import 'api_surface.dart';

void main() {
  test(
    'a named field formal with a private field name is the public parameter',
    () {
      final dir = Directory.systemTemp.createTempSync('api_surface_parse_');
      addTearDown(() => dir.deleteSync(recursive: true));
      File('${dir.path}/box.dart').writeAsStringSync('''
class Box {
  Box({required this._roots, this._name});
  Box.two(this._pos);
}
''');
      File('${dir.path}/entry.dart')
          .writeAsStringSync("library;\n\nexport 'box.dart';\n");
      final names = {
        for (final name in exportedNames('${dir.path}/entry.dart')) name.full,
      };
      expect(names, contains('Box(roots)'));
      expect(names, contains('Box(name)'));
      expect(names, contains('Box.two'));
      expect(names.where((n) => n.contains('pos') || n.contains('_')), isEmpty);
    },
  );
}
