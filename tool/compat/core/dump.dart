/// The canonical text of a store's visible state: one line per key, sorted by
/// key. A model and a store holding the same objects give the same text.
library;

import 'dart:typed_data';

import 'compat_store.dart';
import 'model.dart';
import 'text.dart';

/// The dump of a store, written in one form for the model and for a store.
final class StoreDump {
  const StoreDump._();

  /// The dump of [model]: every key in order, one line each. An unreadable object
  /// has the line `<key> error <name>`, the same line [of] gives for it.
  static String ofModel(ModelStore model) => [
    for (final key in model.keys)
      if (model.unreadableError(key) case final name?)
        '$key error $name'
      else
        dumpLine(
          key,
          model.object(key)!.bytes,
          model.object(key)!.contentType,
          model.object(key)!.metadata,
        ),
  ].join('\n');

  /// The dump of [store]: every key it lists, in order, with the facts and the
  /// bytes of each. A key whose read fails has the line `<key> error <type>`, the
  /// type being the error's runtime type, and no facts.
  static Future<String> of(CompatStore store) async {
    final lines = <String>[];
    for (final key in await store.listKeys('')) {
      Uint8List? bytes;
      try {
        bytes = await store.read(key);
      } catch (error) {
        lines.add('$key error ${error.runtimeType}');
        continue;
      }
      final facts = await store.head(key);
      if (facts == null || bytes == null) {
        throw StateError('$key is listed but has no facts or no bytes');
      }
      lines.add(dumpLine(key, bytes, facts.contentType, facts.metadata));
    }
    return lines.join('\n');
  }
}
