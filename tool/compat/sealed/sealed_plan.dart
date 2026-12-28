/// What a committed store of sealed objects holds, and how it is written: four
/// objects of the lengths where the format's framing turns, by the encryption
/// layer itself, and one with a run table, which this release reads and never
/// writes. The bytes of that one are those of `tool/seal_vectors.py`, a second
/// program that shares no code with cellar. Imports no platform.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/src/rules/reserved_metadata.dart' show metaSeal;

import '../../../test/harness/test_seal_ciphers.dart';
import '../../../test/vectors/seal_1.dart';

/// The bucket of every store: a grant is sealed for a bucket and a key.
const String sealedBucket = 'photos';

/// The stacks a store of sealed objects is written on that run on the VM.
const List<String> sealedNativeStacks = ['sealed', 'sealedParts'];

/// The browser's stack.
const String sealedWebStack = 'webSealed';

/// The number in a store's file names; there is one store for each stack.
const int sealedSeed = 0;

/// The folders of `test/fixtures/compat/` that hold these stores. A committed
/// store never changes: a format that changes adds a folder.
const List<String> sealedFixtureTags = ['v2.0.0-dev.0'];

/// The path of a store's two files under [tag], without their endings.
String sealedFixturePath(String tag, String stack) =>
    'test/fixtures/compat/$tag/$stack/seed_$sealedSeed';

/// One object of the plan. Byte `i` of its plaintext is `i mod 251`.
final class SealedPlanObject {
  /// An object of [size] plaintext bytes at [key].
  const SealedPlanObject(
    this.key,
    this.size, {
    this.contentType,
    this.metadata = const {},
    this.hasRuns = false,
  });

  /// The storage key.
  final String key;

  /// The plaintext's length.
  final int size;

  /// The content type it was written with.
  final String? contentType;

  /// The caller's metadata.
  final Map<String, String> metadata;

  /// Whether its seal entry has a run table.
  final bool hasRuns;

  /// The plaintext.
  Uint8List get plaintext =>
      Uint8List.fromList([for (var i = 0; i < size; i++) i % 251]);
}

/// The chunk size of every object of the plan, the least there is.
const int sealedChunkSize = 4096;

/// The objects of every store: no byte, one byte, one chunk, three chunks, and
/// three chunks sealed in three runs.
const List<SealedPlanObject> sealedPlan = [
  SealedPlanObject('sealed/empty', 0),
  SealedPlanObject('sealed/one', 1),
  SealedPlanObject('sealed/chunk', sealedChunkSize),
  SealedPlanObject(
    'sealed/three',
    3 * sealedChunkSize,
    contentType: 'image/jpeg',
    metadata: {'album': 'x'},
  ),
  SealedPlanObject('user/u1/a.jpg', 8193, hasRuns: true),
];

/// The settings every store is written and read with: cipher 1 and the wrapping
/// key of the vectors.
CellarEncryption sealedPlanEncryption() => CellarEncryption(
  cipher: testAes256Gcm,
  wrappingKeys: WrappingKeys.single(
    WrappingKey(
      'k1',
      Uint8List.fromList([for (var i = 0; i < 32; i++) 0x40 + i]),
    ),
  ),
  chunkSize: sealedChunkSize,
);

/// The encryption layer over [store], as a bucket that holds sealed objects
/// alone.
EncryptedBackend sealedPlanLayer(StorageBackend store) => EncryptedBackend(
  inner: store,
  bucket: sealedBucket,
  encryption: sealedPlanEncryption(),
);

/// Writes every object of the plan into [store], which is empty.
Future<void> writeSealedPlan(StorageBackend store) async {
  final layer = sealedPlanLayer(store);
  for (final object in sealedPlan) {
    if (object.hasRuns) {
      final (:entry, :body) = _runsOfVectors();
      await store.write(
        object.key,
        body,
        WriteOptions(metadata: {metaSeal: entry}),
      );
      continue;
    }
    await layer.write(
      object.key,
      object.plaintext,
      WriteOptions(contentType: object.contentType, metadata: object.metadata),
    );
  }
}

/// The entry and the body of the vectors' object with two later runs.
({String entry, Uint8List body}) _runsOfVectors() {
  final bases = (jsonDecode(sealRefusalsJson) as Map)['bases']! as Map;
  final runs = bases['runs A']! as Map;
  return (
    entry: runs['entry']! as String,
    body: base64.decode(runs['body']! as String),
  );
}

/// The plan as the text of the record beside a store, for a reader that has
/// only the files.
String sealedPlanRecord() {
  final record = {
    'bucket': sealedBucket,
    'chunkSize': sealedChunkSize,
    'objects': [
      for (final object in sealedPlan)
        {
          'contentType': object.contentType,
          'key': object.key,
          'metadata': object.metadata,
          'plaintext': 'byte i is i mod 251',
          'runs': object.hasRuns,
          'size': object.size,
        },
    ],
    'suite': testAes256Gcm.id,
    'wrappingKey': [for (var i = 0; i < 32; i++) (0x40 + i).toRadixString(16)]
        .join(),
    'wrappingKeyId': 'k1',
  };
  return '${const JsonEncoder.withIndent('  ').convert(record)}\n';
}
