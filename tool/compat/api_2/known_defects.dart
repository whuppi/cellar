/// The known defects of an api 2 release: none. Every answer of an api 2 tag is the
/// model's own, so a defect that a 1.0.0 build follows is never applied here.
library;

import '../core/model.dart';

/// The table an api 2 release's [stack] follows: empty for every stack.
List<ModelDefect> knownDefectsOfStack(String stack) => const [];
