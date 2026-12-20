// vm-only: reads pubspec.yaml and the changelog with dart:io.
@TestOn('vm')
library;

import 'dart:io';

import 'package:cellar/src/core/cellar_version.dart';
import 'package:test/test.dart';

/// The package's version: the pubspec's, or the top prerelease heading while
/// the pubspec carries its `0.0.0` placeholder (the release stamps the
/// heading's version over it).
String _packageVersion() {
  final pubspec = File('pubspec.yaml').readAsLinesSync();
  final line = pubspec.firstWhere((l) => l.startsWith('version:'));
  final version = line.substring('version:'.length).trim();
  if (version != '0.0.0') return version;
  final pre = File('CHANGELOG.pre.md').readAsLinesSync();
  final heading = pre.firstWhere(
    (l) => l.startsWith('## '),
    orElse: () => fail('no changelog heading'),
  );
  return heading.substring(3).trim();
}

void main() {
  test('cellarVersion does not drift from the package version', () {
    final package = _packageVersion();
    expect(
      cellarVersion,
      package,
      reason:
          'a stored writer record names this constant; the package version '
          'is $package',
    );
  });

  test('versions compare by semantic-version precedence', () {
    expect(compareCellarVersions('2.0.0', '2.0.0'), 0);
    expect(compareCellarVersions('2.0.1', '2.0.0'), greaterThan(0));
    expect(compareCellarVersions('2.1.0', '2.0.9'), greaterThan(0));
    expect(compareCellarVersions('10.0.0', '9.0.0'), greaterThan(0));
    expect(compareCellarVersions('2.0.0-dev.1', '2.0.0-dev.2'), lessThan(0));
    expect(compareCellarVersions('2.0.0-dev.2', '2.0.0-dev.10'), lessThan(0));
    expect(compareCellarVersions('2.0.0-dev.9', '2.0.0'), lessThan(0));
    expect(compareCellarVersions('2.0.0-dev.0', '1.9.9'), greaterThan(0));
    expect(compareCellarVersions('2.0.0+build.1', '2.0.0+build.2'), 0);
    expect(compareCellarVersions('not a version', '2.0.0'), isNull);
    expect(isNewerWriter('9.0.0'), isTrue);
    expect(isNewerWriter('2.0.0-dev.0'), isFalse);
    expect(isNewerWriter('0.0.1'), isFalse);
  });
}
