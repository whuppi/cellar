import 'dart:typed_data';

/// Published answers of the ciphers cellar numbers.
///
/// Cipher 1: the file gcmEncryptExtIV256.rsp of NIST's GCM test vectors
/// (gcmtestvectors.zip of the Cryptographic Algorithm Validation Program,
/// https://csrc.nist.gov/projects/cryptographic-algorithm-validation-program/cavp-testing-block-cipher-modes),
/// the first case of four of its sections. Cipher 2: RFC 8439, section 2.8.2.
/// Cipher 3: draft-irtf-cfrg-xchacha-03, appendix A.3.1.
const List<KnownAnswer> sealCipherKnownAnswers = [
  KnownAnswer(
    cipherId: 1,
    source: 'NIST gcmEncryptExtIV256, PTlen 0, AADlen 0, count 0',
    key:
        'b52c505a37d78eda5dd34f20c22540ea1b58963cf8e5bf8ffa85f9f24925'
        '05b4',
    nonce: '516c33929df5a3284ff463d7',
    plaintext: '',
    associatedData: '',
    sealed: 'bdc1ac884d332457a1d2664f168c76f0',
  ),
  KnownAnswer(
    cipherId: 1,
    source: 'NIST gcmEncryptExtIV256, PTlen 0, AADlen 128, count 0',
    key:
        '78dc4e0aaf52d935c3c01eea57428f00ca1fd475f5da86a49c8dd73d68c8'
        'e223',
    nonce: 'd79cf22d504cc793c3fb6c8a',
    plaintext: '',
    associatedData: 'b96baa8c1c75a671bfb2d08d06be5f36',
    sealed: '3e5d486aa2e30b22e040b85723a06e76',
  ),
  KnownAnswer(
    cipherId: 1,
    source: 'NIST gcmEncryptExtIV256, PTlen 128, AADlen 0, count 0',
    key:
        '31bdadd96698c204aa9ce1448ea94ae1fb4a9a0b3c9d773b51bb1822666b'
        '8f22',
    nonce: '0d18e06c7c725ac9e362e1ce',
    plaintext: '2db5168e932556f8089a0622981d017d',
    associatedData: '',
    sealed:
        'fa4362189661d163fcd6a56d8bf0405ad636ac1bbedd5cc3ee727dc2ab4a'
        '9489',
  ),
  KnownAnswer(
    cipherId: 1,
    source: 'NIST gcmEncryptExtIV256, PTlen 408, AADlen 160, count 0',
    key:
        '24501ad384e473963d476edcfe08205237acfd49b5b8f33857f8114e863f'
        'ec7f',
    nonce: '9ff18563b978ec281b3f2794',
    plaintext:
        '27f348f9cdc0c5bd5e66b1ccb63ad920ff2219d14e8d631b3872265cf117'
        'ee86757accb158bd9abb3868fdc0d0b074b5f01b2c',
    associatedData: 'adb5ec720ccf9898500028bf34afccbcaca126ef',
    sealed:
        'eb7cb754c824e8d96f7c6d9b76c7d26fb874ffbf1d65c6f64a698d839b0b'
        '06145dae82057ad55994cf59ad7f67c0fa5e85fab8bc95c532fecc594c36'
        'd1550286a7a3f0',
  ),
  KnownAnswer(
    cipherId: 2,
    source: 'RFC 8439, section 2.8.2',
    key:
        '808182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d'
        '9e9f',
    nonce: '070000004041424344454647',
    plaintext:
        '4c616469657320616e642047656e746c656d656e206f662074686520636c'
        '617373206f66202739393a204966204920636f756c64206f666665722079'
        '6f75206f6e6c79206f6e652074697020666f722074686520667574757265'
        '2c2073756e73637265656e20776f756c642062652069742e',
    associatedData: '50515253c0c1c2c3c4c5c6c7',
    sealed:
        'd31a8d34648e60db7b86afbc53ef7ec2a4aded51296e08fea9e2b5a736ee'
        '62d63dbea45e8ca9671282fafb69da92728b1a71de0a9e060b2905d6a5b6'
        '7ecd3b3692ddbd7f2d778b8c9803aee328091b58fab324e4fad675945585'
        '808b4831d7bc3ff4def08e4b7a9de576d26586cec64b61161ae10b594f09'
        'e26a7e902ecbd0600691',
  ),
  KnownAnswer(
    cipherId: 3,
    source: 'draft-irtf-cfrg-xchacha-03, appendix A.3.1',
    key:
        '808182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d'
        '9e9f',
    nonce: '404142434445464748494a4b4c4d4e4f5051525354555657',
    plaintext:
        '4c616469657320616e642047656e746c656d656e206f662074686520636c'
        '617373206f66202739393a204966204920636f756c64206f666665722079'
        '6f75206f6e6c79206f6e652074697020666f722074686520667574757265'
        '2c2073756e73637265656e20776f756c642062652069742e',
    associatedData: '50515253c0c1c2c3c4c5c6c7',
    sealed:
        'bd6d179d3e83d43b9576579493c0e939572a1700252bfaccbed2902c2139'
        '6cbb731c7f1b0b4aa6440bf3a82f4eda7e39ae64c6708c54c216cb96b72e'
        '1213b4522f8c9ba40db5d945b11b69b982c1bb9e3f3fac2bc369488f76b2'
        '383565d3fff921f9664c97637da9768812f615c68b13b52ec0875924c1c7'
        '987947deafd8780acf49',
  ),
];

/// One published answer; every value is in hex.
final class KnownAnswer {
  /// An answer of cipher [cipherId] that [source] prints.
  const KnownAnswer({
    required this.cipherId,
    required this.source,
    required this.key,
    required this.nonce,
    required this.plaintext,
    required this.associatedData,
    required this.sealed,
  });

  /// The number of the cipher.
  final int cipherId;

  /// The document, and the place in it.
  final String source;

  /// The 32 bytes of the key.
  final String key;

  /// The nonce.
  final String nonce;

  /// The plaintext.
  final String plaintext;

  /// The associated data.
  final String associatedData;

  /// The ciphertext and then the tag.
  final String sealed;
}

/// The bytes that [hex] writes.
Uint8List bytesOfHex(String hex) => Uint8List.fromList([
  for (var at = 0; at < hex.length; at += 2)
    int.parse(hex.substring(at, at + 2), radix: 16),
]);
