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
/// One pass over the finished act covers every kill point: a kill leaves a
/// prefix of the same changes, and each subset of a prefix is a subset of the
/// whole. A part written body is named by nothing, so it is not a state of its
/// own. The changes in folders [relevant] refuses are kept in every state and
/// are not counted: by default those inside `.cellar` (locks, owners, the
/// clock).
Future<NameChangeStates> enumerateNameChanges(
  VolatileFileSystem disk, {
  required Future<void> Function() act,
  required Future<Loss?> Function(VolatileFileSystem state) lost,
  bool Function(String folder)? relevant,
}) async {
  disk.settle();
  await act();
  final changes = disk.nameChanges(
    relevant: relevant ?? (folder) => !folder.contains('/.cellar'),
  );
  expect(changes.count, inInclusiveRange(1, 16), reason: 'the name changes');
  var states = 0;
  var bodies = 0;
  var metadata = 0;
  for (var mask = 0; mask < 1 << changes.count; mask++) {
    final state = changes.cut(mask);
    if (state == null) continue;
    states++;
    switch (await lost(state)) {
      case Loss.body:
        bodies++;
      case Loss.metadata:
        metadata++;
      case null:
        break;
    }
  }
  return (states: states, bodies: bodies, metadata: metadata);
}
