/// The shape every `writer` or `reader` gate refusal has, for one owner: the
/// error is readable for a `writer` gate and not for a `reader` gate, names the
/// minor its mark asks for and this build's minor, keeps the store's major
/// within the range this build opens, and carries the message of its gate.
library;

import 'package:cellar/backend.dart';
import 'package:cellar/src/format/mark_law.dart' show buildMinorOf;
import 'package:test/test.dart';

const _writerMessage =
    'A newer build has said that this build may read the store and must not '
    'change it';
const _readerMessage =
    'A newer build has said that this build must not use the store for now';

/// The error of a `writer` gate ([readable] true) or a `reader` gate (false) of
/// [owner]'s mark, which asks for [requiredMinor].
Matcher gateRefusal({
  required String owner,
  required bool readable,
  required int requiredMinor,
}) => isA<IncompatibleStoreError>()
    .having((e) => e.readable, 'readable', readable)
    .having((e) => e.requiredMinor, 'requiredMinor', requiredMinor)
    .having((e) => e.buildMinor, 'buildMinor', buildMinorOf(owner))
    .having((e) => e.found <= e.opensNewest, 'found <= opensNewest', isTrue)
    .having(
      (e) => e.message,
      'message',
      readable ? _writerMessage : _readerMessage,
    );
