// vm-only: compares two files byte for byte with dart:io.
@TestOn('vm')
library;

import 'dart:io';

import 'package:test/test.dart';

/// The tour the console example runs, and the copy the phone app compiles.
const _source = 'example/main.dart';
const _copy = 'example_flutter/lib/tour.dart';

void main() {
  test('the phone app tour is a byte copy of example/main.dart', () {
    final source = File(_source).readAsBytesSync();
    final copy = File(_copy).readAsBytesSync();
    var same = source.length == copy.length;
    for (var i = 0; same && i < source.length; i++) {
      same = source[i] == copy[i];
    }
    expect(
      same,
      isTrue,
      reason: '$_copy differs from $_source: run `make example-tour`',
    );
  });
}
