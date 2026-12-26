/// The stored form of sealed objects in a browser. It goes when the old tests are
/// swept and web_batteries.dart builds again.
@TestOn('browser')
library;

import 'package:test/test.dart';

import '../platform/web/sealed_format_web.dart';

void main() => registerSealedFormatWebTests();
