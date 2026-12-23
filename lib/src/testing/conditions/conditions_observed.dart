import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';

import 'package:cellar/src/testing/kit/expect.dart';

/// The reading of one key: its etag, its bytes and what a read shows, and the
/// announcements of a Cellar, shared by the conditions laws.
/// The metadata the conditions checks write with.
const conditionsMeta = WriteOptions(
  contentType: 'text/a',
  metadata: {'k': 'v'},
);

/// Everything [cellar] announced up to now, in order.
///
/// Writes a marker key and waits for its event: a listener hears events in
/// the order their calls returned, so nothing announced earlier is missing.
Future<List<CellarChange>> announcedSoFar(
  Cellar cellar,
  List<CellarChange> heard,
) async {
  const marker = 'barrier';
  final seen = Completer<void>();
  final sub = cellar.changes.listen((change) {
    if (change is KeyChanged && change.key == marker && !seen.isCompleted) {
      seen.complete();
    }
  });
  await cellar.write(marker, Uint8List(0));
  await seen.future;
  await sub.cancel();
  final earlier = heard.sublist(0, heard.length - 1);
  heard.clear();
  return earlier;
}

/// The bytes of [text], one per code unit.
Uint8List conditionBytes(String text) => Uint8List.fromList(text.codeUnits);

/// What a read of a key shows, to compare before and after a call that must
/// change nothing.
typedef ConditionsSeen = ({
  int size,
  String? contentType,
  String metadata,
  DateTime lastModified,
  String? etag,
  String body,
});

/// What a read of [key] on [stack] shows, or null when the key is absent.
Future<ConditionsSeen?> seenOf(StorageBackend stack, String key) async {
  final info = await stack.head(key);
  if (info == null) return null;
  return (
    size: info.size,
    contentType: info.contentType,
    metadata: (info.metadata.keys.toList()..sort())
        .map((name) => '$name=${info.metadata[name]}')
        .join(','),
    lastModified: info.lastModified,
    etag: info.etag,
    body: String.fromCharCodes(await stack.read(key)),
  );
}

/// The etag of [key] on [stack], which must hold an object.
Future<String> etagOf(StorageBackend stack, String key) async =>
    (await stack.head(key))!.etag!;

/// Runs [call] and returns the [PreconditionFailedError] it throws.
Future<PreconditionFailedError> failureOf(Future<void> Function() call) async {
  try {
    await call();
  } on PreconditionFailedError catch (error) {
    return error;
  }
  fail('the condition held and the call went through');
}

/// What a backend with no conditions throws for a conditional call.
final Matcher conditionsMissing = isA<CapabilityMissingError>().having(
  (e) => e.capability,
  'capability',
  'conditions',
);
