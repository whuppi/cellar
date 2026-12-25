// The public surface a guard reads from a library's source. A named field
// formal `this._x` is the public parameter `x`; a positional one has no public
// name, so it is not in the surface. A member or a class annotated `@internal`
// is in the surface unless the guard asks for user surface only, and a class
// has the public members its supertypes declare.
library;

import 'dart:io';

import 'package:test/test.dart';

import 'api_surface.dart';

/// A temporary library folder with [files]; returns the entry's path.
String _library(Directory dir, Map<String, String> files) {
  files.forEach(
    (name, text) => File('${dir.path}/$name').writeAsStringSync(text),
  );
  return '${dir.path}/entry.dart';
}

void main() {
  test(
    'a named field formal with a private field name is the public parameter',
    () {
      final dir = Directory.systemTemp.createTempSync('api_surface_parse_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final entry = _library(dir, {
        'box.dart': '''
class Box {
  Box({required this._roots, this._name});
  Box.two(this._pos);
}
''',
        'entry.dart': "library;\n\nexport 'box.dart';\n",
      });
      final names = {for (final name in exportedNames(entry)) name.full};
      expect(names, contains('Box(roots)'));
      expect(names, contains('Box(name)'));
      expect(names, contains('Box.two'));
      expect(names.where((n) => n.contains('pos') || n.contains('_')), isEmpty);
    },
  );

  test('a member or class annotated @internal is out of user surface only on request', () {
    final dir = Directory.systemTemp.createTempSync('api_surface_internal_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final entry = _library(dir, {
      'box.dart': '''
import 'package:meta/meta.dart';

class Box {
  void shown() {}
  @internal
  void hidden() {}
  @internal
  set hiddenSetter(int value) {}
}

@internal
class Secret {}
''',
      'entry.dart': "library;\n\nexport 'box.dart';\n",
    });
    final all = {for (final name in exportedNames(entry)) name.full};
    expect(
      all,
      containsAll(['Box.shown', 'Box.hidden', 'Box.hiddenSetter', 'Secret']),
    );
    final user = {
      for (final name in exportedNames(entry, includeInternal: false))
        name.full,
    };
    expect(user, contains('Box.shown'));
    expect(user, isNot(contains('Box.hidden')));
    expect(user, isNot(contains('Box.hiddenSetter')));
    expect(user, isNot(contains('Secret')));
  });

  test('a class has the public members its supertypes declare, through the same tree', () {
    final dir = Directory.systemTemp.createTempSync('api_surface_inherit_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final entry = _library(dir, {
      'base.dart': '''
abstract class Base {
  final String key = '';
  void read() {}
  void _private() {}
}
''',
      'child.dart': '''
import 'base.dart';

final class Child extends Base {
  void own() {}
}
''',
      'entry.dart': "library;\n\nexport 'child.dart';\nexport 'base.dart';\n",
    });
    final inherited = inheritedNames(entry);
    expect(inherited, contains('Child.key'));
    expect(inherited, contains('Child.read'));
    expect(inherited, isNot(contains('Child.own')));
    expect(inherited, isNot(contains('Child._private')));
  });
}
