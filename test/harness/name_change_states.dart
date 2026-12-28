/// Enumerates what a power cut may keep of one act: every subset of the name
/// changes the act left pending that the disk's flush model allows.
library;

import 'package:test/test.dart';

import 'volatile_file_system.dart';

/// How a state broke the promise that an object stays whole.
enum Loss {
  /// No place holds a body that was ever written.
  body,

  /// A body is whole, without the metadata it was written with.
  metadata,
}

/// What [enumerateNameChanges] counted: the states a cut may leave, and those
/// that lost a body or its metadata.
typedef NameChangeStates = ({int states, int bodies, int metadata});

/// Runs [act] over [disk], whose content is made durable first, then opens the
/// disk that every allowed subset of its name changes leaves. [lost] opens one
/// such disk and answers what is lost there, or null.
///
/// The states are opened after the act, and before each full flush inside it: a
/// full flush puts on the disk what a cut just before it could still lose. The
/// two together cover every kill point: a kill leaves a prefix of the changes
/// made since the last full flush, and each subset of a prefix is a subset of
/// the whole. A part written body is named by nothing, so it is not a state of
/// its own. The changes in folders [relevant] refuses are kept in every state
/// and are not counted: by default those inside `.cellar` (locks, owners, the
/// clock).
///
/// Without the look before a full flush, a source that goes before its copy is
/// flushed is not seen: at the end the copy is on the disk.
Future<NameChangeStates> enumerateNameChanges(
  VolatileFileSystem disk, {
  required Future<void> Function() act,
  required Future<Loss?> Function(VolatileFileSystem state) lost,
  bool Function(String folder)? relevant,
}) async {
  disk.settle();
  var changed = 0;
  var states = 0;
  var bodies = 0;
  var metadata = 0;
  Future<void> openAll() async {
    final changes = disk.nameChanges(
      relevant: relevant ?? (folder) => !folder.contains('/.cellar'),
    );
    changed += changes.count;
    for (final state in changes.states) {
      states++;
      expect(states, lessThan(20000), reason: 'an act too large to enumerate');
      switch (await lost(state)) {
        case Loss.body:
          bodies++;
        case Loss.metadata:
          metadata++;
        case null:
          break;
      }
    }
  }

  disk.beforeFullFlush = (_) => openAll();
  try {
    await act();
  } finally {
    disk.beforeFullFlush = null;
  }
  await openAll();
  expect(changed, greaterThan(0), reason: 'the act changed no name');
  return (states: states, bodies: bodies, metadata: metadata);
}
