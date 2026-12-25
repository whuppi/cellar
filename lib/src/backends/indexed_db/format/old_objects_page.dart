/// The old objects' side of one page of a listing.
library;

import 'dart:async';

import 'package:cellar/src/backends/indexed_db/format/old_objects.dart';
import 'package:cellar/src/backends/indexed_db/format/old_tx_views.dart';
import 'package:cellar/src/contract/list_page.dart' show probePrefixesOf;
import 'package:web/web.dart' as web;

/// The old objects of one page of a listing: those the readers scanned, and
/// those found under the prefixes of the last one.
typedef OldObjectsPage = ({List<OldObject> scanned, List<OldObject> probed});

/// The old objects of one page of a listing, placed in [tx], the listing's
/// transaction over the current store and the old spaces: for each of [readers],
/// its first [limit] objects with a key after [after], in record order, and the
/// objects held under the proper prefixes of its last one. These are the
/// candidates the page's merge needs (see `mergePageKeys`). Every request is
/// placed from the answer of the one before it, inside the transaction, and
/// [into] gets the page or the first error.
void placeOldPage(
  web.IDBTransaction tx,
  List<OldObjectReader> readers,
  List<String> spaces,
  String prefix, {
  String? after,
  required int limit,
  required Completer<OldObjectsPage> into,
}) {
  final oldTx = ReadOldTx(tx, spaces.toSet(), prefix, (error, stack) {
    if (!into.isCompleted) into.completeError(error, stack);
  });
  final scanned = <OldObject>[];
  final probed = <OldObject>[];
  var readerAt = 0;
  void nextReader() {
    if (readerAt >= readers.length) {
      into.complete((scanned: scanned, probed: probed));
      return;
    }
    final reader = readers[readerAt++];
    final scope = ScopedOldTx(oldTx, reader.spaces);
    reader.scanIn(
      scope,
      prefix,
      after: after,
      limit: limit,
      then: (objects) {
        scanned.addAll(objects);
        if (objects.length < limit) {
          nextReader();
          return;
        }
        final probes = probePrefixesOf(
          objects.last.key,
          prefix: prefix,
          after: after,
        );
        var probeAt = 0;
        void nextProbe() {
          if (probeAt >= probes.length) {
            nextReader();
            return;
          }
          reader.probeIn(scope, probes[probeAt++], (object) {
            if (object != null) probed.add(object);
            nextProbe();
          });
        }

        nextProbe();
      },
    );
  }

  nextReader();
}
