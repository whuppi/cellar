import 'package:cellar_example_flutter/main.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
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
      expect(
        frame,
        lessThan(600),
        reason: 'the tour did not end in 600 frames',
      );
      await tester.pump(const Duration(milliseconds: 100));
    }

    expect(find.textContaining('The tour failed'), findsNothing);

    // The list builds its lines lazily, so a section's first line is built
    // only once the list has been dragged near it. Then it is brought into
    // view and its box is checked against the list's own box.
    final scrollable = find.byType(Scrollable).first;
    final viewport = tester.getRect(scrollable);
    for (final section in _sections) {
      final lines = find.textContaining('$section.');
      for (var drags = 0; lines.evaluate().isEmpty; drags++) {
        expect(drags, lessThan(60), reason: 'no line of $section in the list');
        await tester.drag(scrollable, const Offset(0, -300));
        await tester.pump();
      }
      final firstLine = lines.first;
      await tester.ensureVisible(firstLine);
      await tester.pump();
      expect(
        tester.getRect(firstLine).overlaps(viewport),
        isTrue,
        reason: 'no line of $section is on screen',
      );
    }
  });
}
