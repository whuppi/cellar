/// The order that the tests pin a walk and its cursor to.
///
/// No order is promised to a caller. The walk yields keys in the order of the
/// names on disk: within a folder a file sorts as its name and a folder as its
/// name and `/`, and a cursor resumes on that same order. A test that compares
/// a walk with a sorted list compares it with this order, computed from the
/// names of each key.
library;

import 'package:cellar/src/backends/file_system/format/file_system_names.dart'
    show pathOf;

/// The order of the keys [a] and [b] on disk, comparing their names level by
/// level.
int diskNameOrder(String a, String b) {
  final x = pathOf(a);
  final y = pathOf(b);
  for (var i = 0; i < x.length && i < y.length; i++) {
    final kx = i == x.length - 1 ? x[i] : '${x[i]}/';
    final ky = i == y.length - 1 ? y[i] : '${y[i]}/';
    final order = kx.compareTo(ky);
    if (order != 0) return order;
  }
  return x.length.compareTo(y.length);
}
