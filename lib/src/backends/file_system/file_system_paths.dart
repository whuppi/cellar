/// The one parent and the one name of a path the file-system backend works
/// with. Such a path is in the form cellar uses: `/` between names, and no
/// `\`, which is a character of a name.
library;

/// The folder [path] lies in: the text before its last `/`. A root is its own
/// parent: `/`, and a drive `C:`. A name with no `/` lies in the empty folder.
String parentOf(String path) {
  final slash = path.lastIndexOf('/');
  if (slash < 0) return path.endsWith(':') ? path : '';
  if (slash == 0) return '/';
  return path.substring(0, slash);
}

/// The form of a base folder that the port takes: absolute, `/` between names,
/// no trailing separator, no doubled separator and no `.` name. A relative path
/// is made absolute from [cwd]. `..` stays: it is not resolved by text. A root
/// stays a root (`/`, `C:/`). On Windows [given] may carry a `\\?\` prefix, a
/// drive, or a `\\server\share` form; `\` separates names there and only there.
String baseForm(String given, {required bool windows, required String cwd}) {
  var text = windows ? given.replaceAll(r'\', '/') : given;
  if (windows) {
    if (text.startsWith('//?/UNC/')) {
      text = '//${text.substring(8)}';
    } else if (text.startsWith('//?/')) {
      text = text.substring(4);
    }
  }
  final drive = windows && RegExp(r'^[a-zA-Z]:').hasMatch(text);
  final unc = windows && !drive && text.startsWith('//');
  if (!drive && !unc && !text.startsWith('/')) {
    // The current folder is absolute in the host's own form; one that does not
    // look so here is a rule read on the wrong host.
    final absolute = windows
        ? RegExp(r'^([a-zA-Z]:|[/\\]{2})').hasMatch(cwd)
        : cwd.startsWith('/');
    if (!absolute) {
      throw ArgumentError.value(cwd, 'cwd', 'is no absolute folder');
    }
    return baseForm('$cwd/$given', windows: windows, cwd: cwd);
  }
  final head = drive
      ? '${text.substring(0, 2)}/'
      : unc
      ? '//'
      : '/';
  final rest = drive
      ? text.substring(2)
      : unc
      ? text.substring(2)
      : text;
  final names = [
    for (final name in rest.split('/'))
      if (name.isNotEmpty && name != '.') name,
  ];
  return '$head${names.join('/')}';
}

/// The folders above [path], nearest first, each the parent of the one before.
/// Each parent is shorter than its child, so the walk ends by itself: at a
/// root, which is its own parent, or at a name with no folder above it.
List<String> foldersAbove(String path) {
  final above = <String>[];
  var child = path;
  while (true) {
    final parent = parentOf(child);
    if (parent.isEmpty || parent == child) return above;
    above.add(parent);
    child = parent;
  }
}

/// The last name of [path]: the text after its last `/`, or the whole path.
String nameOf(String path) {
  final slash = path.lastIndexOf('/');
  return slash < 0 ? path : path.substring(slash + 1);
}
