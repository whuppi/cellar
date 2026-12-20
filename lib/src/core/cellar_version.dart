/// The version of cellar this build is: what a store's writer record names
/// after this build writes to it. Kept equal to the package's version by a
/// guard.
const String cellarVersion = '2.0.0-dev.0';

/// Compares two cellar versions by semantic-version precedence: numeric
/// major.minor.patch first, then a `-` prerelease (absent is newer; a numeric
/// identifier is below an alphanumeric one, and `2.0.0-dev.2` is below
/// `2.0.0-dev.10`). Build metadata after `+` is ignored. Null when either
/// version does not parse.
int? compareCellarVersions(String a, String b) {
  final left = _Version.parse(a);
  final right = _Version.parse(b);
  if (left == null || right == null) return null;
  return left.compareTo(right);
}

/// Whether [writer], a store's recorded cellar version, is newer than this
/// build.
bool isNewerWriter(String writer) =>
    (compareCellarVersions(writer, cellarVersion) ?? 0) > 0;

/// The one notice a build tells when a store was last written by a newer
/// cellar: a hint, never a refusal.
String newerWriterNotice(String writer) =>
    'this store was last written by cellar $writer, a newer version than '
    'this build ($cellarVersion); this build ignores what it does not know';

final RegExp _versionPattern = RegExp(
  r'^(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z.-]+))?(?:\+[0-9A-Za-z.-]+)?$',
);

final class _Version {
  const _Version(this.major, this.minor, this.patch, this.pre);

  static _Version? parse(String text) {
    final match = _versionPattern.firstMatch(text);
    if (match == null) return null;
    final major = int.tryParse(match.group(1)!);
    final minor = int.tryParse(match.group(2)!);
    final patch = int.tryParse(match.group(3)!);
    if (major == null || minor == null || patch == null) return null;
    final pre = match.group(4);
    return _Version(major, minor, patch, pre?.split('.'));
  }

  final int major;
  final int minor;
  final int patch;
  final List<String>? pre;

  int compareTo(_Version other) {
    if (major != other.major) return major.compareTo(other.major);
    if (minor != other.minor) return minor.compareTo(other.minor);
    if (patch != other.patch) return patch.compareTo(other.patch);
    final a = pre;
    final b = other.pre;
    if (a == null && b == null) return 0;
    if (a == null) return 1;
    if (b == null) return -1;
    for (var i = 0; i < a.length && i < b.length; i++) {
      final an = int.tryParse(a[i]);
      final bn = int.tryParse(b[i]);
      if (an != null && bn != null) {
        if (an != bn) return an.compareTo(bn);
      } else if (an != null) {
        return -1;
      } else if (bn != null) {
        return 1;
      } else {
        final order = a[i].compareTo(b[i]);
        if (order != 0) return order;
      }
    }
    return a.length.compareTo(b.length);
  }
}
