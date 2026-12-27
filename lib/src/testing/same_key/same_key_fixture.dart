import 'dart:typed_data';

import 'package:cellar/backend.dart';

import 'package:cellar/src/testing/kit/bytes_by.dart';
import 'package:cellar/src/testing/kit/expect.dart';
import 'package:cellar/src/testing/same_key/streamed_write.dart';

/// The key the same-key checks write.
const sameKeyKey = 'photos/one';

/// The older of the two objects the same-key checks write.
final Uint8List sameKeyOlder = patternBytes(300, 3);

/// The newer of the two objects the same-key checks write.
final Uint8List sameKeyNewer = patternBytes(500, 11);

/// [length] bytes of a pattern that [salt] shifts, so two objects differ.
Uint8List patternBytes(int length, int salt) =>
    bytesBy(length, (i) => (i * 7 + salt) % 251);

/// Expects [key] on [backend] to hold [bytes] with [type] and [metadata], in
/// one piece: the size `head` names and the bytes a read returns agree.
Future<void> expectObject(
  StorageBackend backend,
  String key,
  Uint8List bytes, {
  required String type,
  required Map<String, String> metadata,
}) async {
  final info = await backend.head(key);
  expect(info, isNotNull, reason: 'the key holds an object');
  expect(info!.size, bytes.length, reason: 'head names the size of the bytes');
  expect(info.contentType, type);
  expect(info.metadata, metadata);
  expect(await backend.read(key), bytes);
}

/// The writes of [sameKeyKey] that the same-key checks make on one stack.
final class SameKeyFixture {
  /// The fixture of the checks of one stack.
  const SameKeyFixture({
    required this.backend,
    required this.serializesStreams,
    required this.reportsProgress,
  });

  /// The backend of the running check.
  final StorageBackend Function() backend;

  /// Whether the stack holds a key from the start of a streamed write to its
  /// end.
  final bool serializesStreams;

  /// Whether the stack reports the progress of a streamed write.
  final bool reportsProgress;

  /// A streamed write of [bytes] to [sameKeyKey], tagged [tag].
  StreamedWrite streamed(Uint8List bytes, String tag) => StreamedWrite(
    backend(),
    sameKeyKey,
    bytes,
    type: 'type/$tag',
    metadata: {'writer': tag},
    reportsProgress: reportsProgress,
  );

  /// A buffered write of [bytes] to [sameKeyKey], tagged [tag].
  Future<void> writeWhole(Uint8List bytes, String tag) => backend().write(
    sameKeyKey,
    bytes,
    WriteOptions(contentType: 'type/$tag', metadata: {'writer': tag}),
  );

  /// Expects [sameKeyKey] to hold what the write tagged [tag] wrote.
  Future<void> expectWriter(Uint8List bytes, String tag) => expectObject(
    backend(),
    sameKeyKey,
    bytes,
    type: 'type/$tag',
    metadata: {'writer': tag},
  );
}
