import 'package:cellar/backend.dart';

import 'package:cellar/src/testing/kit/expect.dart';
import 'package:cellar/src/testing/kit/suite.dart';

/// The capabilities of a backend are fixed for its life: a value read twice is
/// the same object, so a caller may keep it.
void capabilitiesLaw(Suite s, StorageBackend Function() backend) {
  s.check('capabilities is the same object on every read', () async {
    final stack = backend();
    expect(identical(stack.capabilities, stack.capabilities), isTrue);
  });
}
