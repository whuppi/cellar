import 'dart:js_interop';

import 'package:cellar/src/contract/list_page.dart' show prefixEnd;
import 'package:web/web.dart' as web;

/// The keys that begin with [prefix] and, when [after] is given, sort after it.
///
/// Every range of the store ends at [prefixEnd], so a key with a U+FFFF unit
/// after the prefix is inside it. A prefix with no end is open above, which is
/// exact: every key at or after it begins with it.
web.IDBKeyRange keysUnder(String prefix, {String? after}) =>
    keysFrom(after ?? prefix, open: after != null, prefix: prefix);

/// The keys from [lower] that begin with [prefix] ([lower] itself excluded
/// when [open]). [lower] must begin with [prefix] or sort after it.
web.IDBKeyRange keysFrom(
  String lower, {
  bool open = false,
  required String prefix,
}) {
  final end = prefixEnd(prefix);
  if (end == null) {
    return web.IDBKeyRange.lowerBound(lower.toJS, open);
  }
  return web.IDBKeyRange.bound(lower.toJS, end.toJS, open, true);
}

/// The part rows of the objects whose key begins with [prefix], or null, every
/// row, for the empty prefix. A part row's key is an array that begins with the
/// object's key.
web.IDBKeyRange? partsUnder(String prefix) {
  if (prefix.isEmpty) return null;
  final lower = <JSAny>[prefix.toJS].toJS;
  final end = prefixEnd(prefix);
  if (end == null) return web.IDBKeyRange.lowerBound(lower);
  return web.IDBKeyRange.bound(lower, <JSAny>[end.toJS].toJS, false, true);
}
