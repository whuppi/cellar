import 'package:cellar_example_flutter/main.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

/// The sections of the tour, in the order example/main.dart prints them.
const _sections = [
  'store',
  'stream',
  'buckets',
  'scope',
  'watch',
  'encrypt',
  'materialize',
  'volume',
  'backend',
  'errors',
];

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('the tour ends, without an error, with a line of each section', (
    tester,
  ) async {
    await tester.pumpWidget(const ShowcaseApp());

    // The tour does real file I/O, so frames are pumped until its spinner is gone.
    for (
      var frame = 0;
      find.byType(CircularProgressIndicator).evaluate().isNotEmpty;
      frame++
    ) {
      expect(frame, lessThan(600), reason: 'the tour did not end in 600 frames');
      await tester.pump(const Duration(milliseconds: 100));
    }

    expect(find.textContaining('The tour failed'), findsNothing);

    final scrollable = find.byType(Scrollable).first;
    for (final section in _sections) {
      final line = find.textContaining('$section.');
      await tester.scrollUntilVisible(line.first, 300, scrollable: scrollable);
      expect(line, findsWidgets, reason: 'no line of $section is on screen');
    }
  });
}
