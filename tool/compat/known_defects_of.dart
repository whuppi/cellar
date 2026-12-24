/// The known defects a committed fixture of a tag follows, for the repo side (the
/// generators and the batteries, never the copied driver): the table of the tag's
/// api, under one stack.
library;

import 'api_1/known_defects.dart' as api1;
import 'api_2/known_defects.dart' as api2;
import 'core/fixture_stacks.dart';
import 'core/model.dart';

/// The known defects of [tag]'s api under [stack].
List<ModelDefect> knownDefectsOf(String tag, String stack) =>
    switch (compatTags[tag]!.api) {
      1 => api1.knownDefectsOfStack(stack),
      _ => api2.knownDefectsOfStack(stack),
    };
