// vm-only: packs folders. The stored form of sealed objects; it goes when the old
// tests are swept and the shared runners build again.
@TestOn('vm')
library;

import 'package:test/test.dart';

import '../platform/native/sealed_format_native.dart';

void main() => registerSealedFormatNativeTests();
