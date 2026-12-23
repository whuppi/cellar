// vm-only: reads lib with dart:io.
@TestOn('vm')
library;

import 'dart:io';

import 'package:test/test.dart';

/// A change of a truth raises the bucket's commit counter; the sites below
/// make a write that counts none. Each is a file and the member that holds the
/// literal `counts: false`, `counts = false` or the state key's exclusion
/// `counts: !isStateKey(...)`, with the reason it counts nothing. A new site
/// names its member here, with its reason, or the guard fails.
const _sites = <({String file, String member, String reason})>[
  (
    file: 'lib/src/backends/file_system/file_system_backend_native.dart',
    member: '_commitLocked',
    reason:
        'the bucket state record is a hint, not a truth: its write counts none',
  ),
  (
    file: 'lib/src/backends/file_system/file_system_backend_native.dart',
    member: 'delete',
    reason: 'the bucket state record is a hint, not a truth: its delete counts none',
  ),
  (
    file: 'lib/src/backends/file_system/file_system_backend_native.dart',
    member: '_replaceMetadata',
    reason: 'the bucket state record is a hint, not a truth: its metadata change counts none',
  ),
  (
    file: 'lib/src/backends/indexed_db/indexed_db_store.dart',
    member: 'mark',
    reason: 'a read of the counter: a count that moved on a read would hide another instance\'s commit',
  ),
  (
    file: 'lib/src/backends/indexed_db/indexed_db_store.dart',
    member: '_commitRecord',
    reason:
        'the bucket state record is a hint, not a truth: its write counts none',
  ),
  (
    file: 'lib/src/backends/indexed_db/indexed_db_store.dart',
    member: 'delete',
    reason: 'the bucket state record is a hint, not a truth: its delete counts none',
  ),
  (
    file: 'lib/src/backends/indexed_db/indexed_db_store.dart',
    member: 'replaceMetadata',
    reason: 'the bucket state record is a hint, not a truth: its metadata change counts none',
  ),
  (
    file: 'lib/src/backends/indexed_db/indexed_db_store.dart',
    member: '_commitCopiedRecord',
    reason:
        'the bucket state record is a hint, not a truth: its copy counts none',
  ),
  (
    file: 'lib/src/backends/indexed_db/indexed_db_store.dart',
    member: '_commitMovedRecord',
    reason:
        'the bucket state record is a hint, not a truth: its move counts none',
  ),
  (
    file: 'lib/src/backends/indexed_db/indexed_db_store.dart',
    member: '_putPartBlob',
    reason: 'a part of a generation no record names yet: the record that names it counts',
  ),
  (
    file: 'lib/src/backends/indexed_db/indexed_db_store.dart',
    member: '_deletePart',
    reason: 'a part removed by the sweep of a generation no record names: nothing a reader sees changes',
  ),
  (
    file: 'lib/src/backends/indexed_db/indexed_db_store.dart',
    member: '_deletePartsIfDead',
    reason: 'the sweep of dead parts: the record that replaced them already counted',
  ),
  (
    file: 'lib/src/backends/indexed_db/indexed_db_store.dart',
    member: 'stamp',
    reason: 'an age stamp is not a truth: the body, the content type and the metadata keep their rev',
  ),
  (
    file: 'lib/src/backends/indexed_db/indexed_db_store.dart',
    member: 'rungWrite',
    reason: 'a write of an older layout\'s rung: the caller says whether it counts, and the drain does not',
  ),
  (
    file: 'lib/src/backends/indexed_db/indexed_db_store.dart',
    member: 'putTombstone',
    reason: 'the tombstone of a copy in progress: the copy counts once, when commitVolumeCopy commits it',
  ),
  (
    file: 'lib/src/backends/indexed_db/indexed_db_store.dart',
    member: 'removeTombstone',
    reason: 'the removal of a tombstone a copy or a sweep has already accounted for',
  ),
  (
    file: 'lib/src/backends/indexed_db/format/old_objects_engine.dart',
    member: 'rungWrite',
    reason: 'the drain of an older layout: the object\'s bytes and metadata are unchanged by the move',
  ),
  (
    file: 'lib/src/backends/indexed_db/format/old_objects_engine.dart',
    member: 'moveNow',
    reason: 'the drain moves an object of an older layout into the current one: its bytes and metadata are unchanged',
  ),
];

final _literal = RegExp(r'counts(?::| =)\s*(false|!(?:keys\.)?isStateKey)');

/// A member declared at the two-space indent of a class, with the name before
/// its parameter list or type parameters.
final _declared = RegExp(
  r'^  [A-Za-z_][^=;]*?\b([A-Za-z_]\w*)\s*(?:<[^>()]*>)?\(',
);

void main() {
  test(
    'counts: false stands only at the listed sites, each with its reason',
    () {
      final found = <String>{};
      for (final entity in Directory('lib').listSync(recursive: true)) {
        if (entity is! File || !entity.path.endsWith('.dart')) continue;
        final path = entity.path.replaceAll(r'\', '/');
        String? member;
        for (final line in entity.readAsLinesSync()) {
          final decl = _declared.firstMatch(line);
          if (decl != null) member = decl.group(1);
          if (_literal.hasMatch(line)) found.add('$path|$member');
        }
      }
      final listed = {for (final site in _sites) '${site.file}|${site.member}'};
      expect(
        found.difference(listed),
        isEmpty,
        reason:
            'a site that counts none is not listed in counts_guard_test.dart',
      );
      expect(
        listed.difference(found),
        isEmpty,
        reason: 'a listed site no longer holds counts: false',
      );
      for (final site in _sites) {
        expect(
          site.reason.trim(),
          isNotEmpty,
          reason: '${site.member} has no reason',
        );
      }
    },
  );
}
