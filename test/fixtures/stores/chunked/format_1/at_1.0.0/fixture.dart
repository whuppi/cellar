/// The 1.0.0 chunk-layer fixtures: what tag v1.0.0 left behind for the stack
/// `ChunkedBackend(backing: FileSystemBackend(...))`, and for the same stack
/// under `EncryptedBackend`.
///
/// `fs/` was copied from the store a scratch test wrote through the plain
/// chunked stack on tag v1.0.0. `encrypted-fs/` was written once by tag
/// v1.0.0's stack from two scratch scripts that do not live in this tree
/// (`make_encrypted_fixture.dart` and `v1_fake_encryptor.dart`); their key
/// lines are kept here so the bytes can be explained.
///
/// The stack it wrote through:
/// `EncryptedBackend(inner: ChunkedBackend(backing: FileSystemBackend(path),
/// chunkSize: 64), encryptor: FixtureEncryptor(streamChunkSize: 64),
/// keyResolver: const FixtureKeyResolver('fixture'))`.
///
/// Its bodies are `pattern(n, salt)` =
/// `Uint8List.fromList([for (var i = 0; i < n; i++) (i * 7 + salt) % 251])`,
/// written as `plain` (150, salt 1; contentType `text/plain`, metadata
/// `{'k': 'v'}`), `nested/dir` (7, salt 2) and `multi` (300, salt 3;
/// contentType `application/octet-stream`, metadata `{'chunks': 'many'}`),
/// and then read back through 1.0.0 before the folder was kept.
///
/// `encrypted-fs-streamed/` was written once by the same stack through
/// `writeStream`: `empty`, `one`, `full64`, `full` and `partial` (see the
/// records and expected objects below).
///
/// `FixtureEncryptor` (implementing 1.0.0's `FileEncryptor`):
/// - magic `const _magic = [0x46, 0x41, 0x4B, 0x45]`;
///   `headerSize => 32`; `chunkMacSize => 4`;
/// - header: magic at 0..4; `size.setUint32(4, originalSize % 0x100000000,
///   Endian.little); size.setUint32(8, originalSize ~/ 0x100000000,
///   Endian.little); size.setUint32(12, chunkSize, Endian.little);` and the
///   16-byte nonce at 16..32;
/// - `streamChunkSize` is the effective chunk size in both `encryptBytes` and
///   `encryptStream`; a chunk's bytes are `_xor(chunk, key)` =
///   `bytes[i] ^ keyBytes[i % keyBytes.length]` followed by 4 MAC bytes;
/// - the MAC is `sum = (sum + b) & 0xFFFFFFFF` over the nonce bytes, then
///   `chunkIndex`, then the encrypted body, written as four big-endian bytes.
library;

import '../../../../../harness/fixture_law.dart';

/// The objects in `fs/`: keys, bodies, content types and metadata.
const List<ExpectedObject> chunkedFileSystemObjects = [
  ExpectedObject(
    key: 'a-1',
    size: 150,
    sha256: '5c98db629a829fe9475d9e555b9c8e0269e602da06112f65d3d01e670a07b4ed',
    contentType: 'application/octet-stream',
    metadata: {'k': 'v'},
  ),
  ExpectedObject(
    key: 'a-2',
    size: 150,
    sha256: '5c98db629a829fe9475d9e555b9c8e0269e602da06112f65d3d01e670a07b4ed',
    contentType: 'application/octet-stream',
    metadata: {'k': 'v'},
  ),
  ExpectedObject(
    key: 'a.txt',
    size: 150,
    sha256: '46cc88eb40cfc63fa276ff37c302a8f9b46523e4a02451acecd815313747c635',
    contentType: 'application/octet-stream',
    metadata: {'k': 'v'},
  ),
  ExpectedObject(
    key: 'a/b',
    size: 150,
    sha256: '5c98db629a829fe9475d9e555b9c8e0269e602da06112f65d3d01e670a07b4ed',
    contentType: 'application/octet-stream',
    metadata: {'k': 'v'},
  ),
  ExpectedObject(
    key: 'aA',
    size: 150,
    sha256: '875b34659b61c448fe61de57e0c11fbd1733e4ce491d12362818d5254c833d95',
    contentType: 'application/octet-stream',
    metadata: {'k': 'v'},
  ),
  ExpectedObject(
    key: 'a_b',
    size: 150,
    sha256: '5c98db629a829fe9475d9e555b9c8e0269e602da06112f65d3d01e670a07b4ed',
    contentType: 'application/octet-stream',
    metadata: {'k': 'v'},
  ),
  ExpectedObject(
    key: 'a__x',
    size: 150,
    sha256: 'a5ac94db24c5df23900de5e346baf833bab7cb2b9b4f9e9c50df25f9650afa5c',
    contentType: 'application/octet-stream',
    metadata: {'k': 'v'},
  ),
  ExpectedObject(
    key: 'b',
    size: 3,
    sha256: 'e740a6faf2db65f5853148d75d9a335d7c4b94ab106fe5f237bc34fdcfc74584',
    contentType: null,
    metadata: {},
  ),
];

/// One stored file of `encrypted-fs-streamed/`, as an object record.
final class StreamedRecord {
  const StreamedRecord({
    required this.key,
    required this.bodyBase64,
    required this.contentType,
    required this.metadata,
  });

  /// The record key in the old chunk layout.
  final String key;

  /// The stored bytes, base64 encoded.
  final String bodyBase64;

  /// The content type the old manifest carried.
  final String? contentType;

  /// The metadata the old manifest carried.
  final Map<String, String> metadata;
}

/// The records of `encrypted-fs-streamed/`, written through 1.0.0's
/// `writeStream` by the same stack and fixture encryptor as `encrypted-fs/`:
/// `empty` (0 bytes), `one` (7, salt 2), `full64` (64, salt 5; its last
/// chunk is full), `full` (128, salt 4; its last chunk is full) and `partial`
/// (150, salt 1).
const List<StreamedRecord> chunkedEncryptedStreamedRecords = [
  StreamedRecord(
    key: 'empty__g0__c0',
    bodyBase64: 'RkFLRQAAAAAAAAAAQAAAAE1lbHN6gYiPlp2kq7K5wcgAAAkZ',
    contentType: null,
    metadata: {},
  ),
  StreamedRecord(
    key: 'empty__manifest',
    bodyBase64: '',
    contentType: null,
    metadata: {
      'generation': '0',
      'chunkCount': '1',
      'totalSize': '36',
      'encrypted': 'true',
      'originalSize': '0',
    },
  ),
  StreamedRecord(
    key: 'full64__g0__c0',
    bodyBase64: 'RkFLRQAAAAAAAAAAQAAAAFtiaXB3foaNlJuiqbC3vsVjZWtuVFpKUFQ8PycrBQEHDQj2+PT+9t7Zwcmnr7mvqg==',
    contentType: null,
    metadata: {},
  ),
  StreamedRecord(
    key: 'full64__g0__c1',
    bodyBase64: 'kJ6WnG91YG5QTFZeRjE5IT8HARcCCPbu9PDY09vH2aUAACfb',
    contentType: null,
    metadata: {},
  ),
  StreamedRecord(
    key: 'full64__manifest',
    bodyBase64: '',
    contentType: null,
    metadata: {
      'generation': '0',
      'chunkCount': '2',
      'totalSize': '100',
      'encrypted': 'true',
      'originalSize': '64',
    },
  ),
  StreamedRecord(
    key: 'full__g0__c0',
    bodyBase64: 'RkFLRQAAAAAAAAAAQAAAAAEIDxYdJCsyOUBHTlZdZGtiYmptVVVLU1U7PiQqOgAEDA/3+/Xx993YxsikrqauqQ==',
    contentType: null,
    metadata: {},
  ),
  StreamedRecord(
    key: 'full__g0__c1',
    bodyBase64: 'kZmXn2x0Z29TTUlfRTA+IDwGDhYBCfHv9/Hn0tjG3qQAACJXr7mvqpCelpxvdWBuUExWXkYxOSE/BwEXAgj27g==',
    contentType: null,
    metadata: {},
  ),
  StreamedRecord(
    key: 'full__g0__c2',
    bodyBase64: '9PDY09vH2aWjqayqlIiSaX96YG5GTFhASzM/MT0LEQQCDODqAAAgGQ==',
    contentType: null,
    metadata: {},
  ),
  StreamedRecord(
    key: 'full__manifest',
    bodyBase64: '',
    contentType: null,
    metadata: {
      'generation': '0',
      'chunkCount': '3',
      'totalSize': '168',
      'encrypted': 'true',
      'originalSize': '128',
    },
  ),
  StreamedRecord(
    key: 'one__g0__c0',
    bodyBase64: 'RkFLRQAAAAAAAAAAQAAAAH6FjJSboqmwt77FzNPa4ehkYGhja1dJAAANzw==',
    contentType: null,
    metadata: {},
  ),
  StreamedRecord(
    key: 'one__manifest',
    bodyBase64: '',
    contentType: null,
    metadata: {
      'generation': '0',
      'chunkCount': '1',
      'totalSize': '43',
      'encrypted': 'true',
      'originalSize': '7',
    },
  ),
  StreamedRecord(
    key: 'partial__g0__c0',
    bodyBase64: 'RkFLRQAAAAAAAAAAQAAAAAoRGB8mLTQ7QklRWF9mbXRnYXdiaFZOVFA4MzsnOQUDCQwK9Ojy8trdxcXbo6Wrrg==',
    contentType: null,
    metadata: {},
  ),
  StreamedRecord(
    key: 'partial__g0__c1',
    bodyBase64: 'lJqKkGtxZGJsQEpaQjU9PTM7DRMGDPLi6Pzk19/D3dkAACJ/oKSsr5eblZFqcmVtbUNLXUM2PCIyOAwUBw/z7Q==',
    contentType: null,
    metadata: {},
  ),
  StreamedRecord(
    key: 'partial__g0__c2',
    bodyBase64: '6f/l0N7A3KautqGpkY+XkXx/Z2tFQUdNSDY4ND42HhkBCefvAAAhUvb+5tHZwd+nobeiqJaOlJB9eGZoRE4AAA==',
    contentType: null,
    metadata: {},
  ),
  StreamedRecord(
    key: 'partial__g0__c3',
    bodyBase64: 'Efo=',
    contentType: null,
    metadata: {},
  ),
  StreamedRecord(
    key: 'partial__manifest',
    bodyBase64: '',
    contentType: null,
    metadata: {
      'generation': '0',
      'chunkCount': '4',
      'totalSize': '194',
      'encrypted': 'true',
      'originalSize': '150',
    },
  ),
];

/// The objects in `encrypted-fs-streamed/`, as their plaintext reads back.
const List<ExpectedObject> chunkedEncryptedStreamedObjects = [
  ExpectedObject(
    key: 'empty',
    size: 0,
    sha256: 'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
    contentType: null,
    metadata: {},
  ),
  ExpectedObject(
    key: 'one',
    size: 7,
    sha256: '5d0c8c27c753c67dced0d003a3d549b909577a662f7547cb0354cfdec24507da',
    contentType: null,
    metadata: {},
  ),
  ExpectedObject(
    key: 'full64',
    size: 64,
    sha256: '0420ebbb8140597ac34961d3621eb564ec6804282998b0c8f435eeb27dba43f1',
    contentType: null,
    metadata: {},
  ),
  ExpectedObject(
    key: 'full',
    size: 128,
    sha256: '8c4406cb21b5ccb4eaa2f69a97cb3d9696359c779f9834c8a4095731090ba766',
    contentType: null,
    metadata: {},
  ),
  ExpectedObject(
    key: 'partial',
    size: 150,
    sha256: '9ed15b7a29d4a8412ead7e2b1a0f531370b0498beb86b4e868d756896d9f991d',
    contentType: null,
    metadata: {},
  ),
];

/// The objects in `encrypted-fs/`, as 1.0.0 read them back after decryption.
const List<ExpectedObject> chunkedEncryptedObjects = [
  ExpectedObject(
    key: 'multi',
    size: 300,
    sha256: '36da72897e604580cf2b86856c904efddc5f84d90fa1766492cf6ccf35b97ddc',
    contentType: 'application/octet-stream',
    metadata: {'chunks': 'many'},
  ),
  ExpectedObject(
    key: 'nested/dir',
    size: 7,
    sha256: '5d0c8c27c753c67dced0d003a3d549b909577a662f7547cb0354cfdec24507da',
    contentType: null,
    metadata: {},
  ),
  ExpectedObject(
    key: 'plain',
    size: 150,
    sha256: '9ed15b7a29d4a8412ead7e2b1a0f531370b0498beb86b4e868d756896d9f991d',
    contentType: 'text/plain',
    metadata: {'k': 'v'},
  ),
];

/// The key of the FakeEncryptor the encrypted fixture was written with.
const String chunkedEncryptedKey = 'fixture';
