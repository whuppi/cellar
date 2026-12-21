/// The canonical text of a store's visible state: one line per key, sorted by
/// key. A model and a store holding the same objects give the same text.
library;

import 'compat_store.dart';
import 'model.dart';
import 'text.dart';

/// The dump of a store, written in one form for the model and for a store.
final class StoreDump {
  const StoreDump._();

  /// The dump of [model]: every key in order, one line each.
  static String ofModel(ModelStore model) => [
    for (final key in model.keys)
      dumpLine(
        key,
        model.object(key)!.bytes,
        model.object(key)!.contentType,
        model.object(key)!.metadata,
      ),
  ].join('\n');

  /// The dump of [store]: every key it lists, in order, with the facts and the
  /// bytes of each.
  static Future<String> of(CompatStore store) async {
    final lines = <String>[];
    for (final key in await store.listKeys('')) {
      final facts = await store.head(key);
      final bytes = await store.read(key);
      if (facts == null || bytes == null) {
        throw StateError('$key is listed but has no facts or no bytes');
      }
      lines.add(dumpLine(key, bytes, facts.contentType, facts.metadata));
    }
    return lines.join('\n');
  }
}
