import 'dart:math';

import 'package:cellar/cellar.dart';

import 'in_memory_backend.dart';

/// A store whose walk yields its entries in a new order on each call. A walk
/// promises no order, so every law of a walk must hold for it.
class ShuffledWalkBackend extends InMemoryBackend {
  int _walks = 0;

  @override
  Stream<ObjectEntry> walk(String prefix, {bool withInfo = false}) {
    final seed = _walks++;
    return Stream.fromFuture(super.walk(prefix, withInfo: withInfo).toList())
        .asyncExpand((entries) {
          entries.shuffle(Random(seed));
          return Stream.fromIterable(entries);
        });
  }
}
