/// Published answers of the primitives the seal format uses, in hex, each
/// copied from the document it names.
library;

/// One published answer of an AEAD.
typedef SealKnownAnswer = ({
  String source,
  int cipherId,
  String key,
  String nonce,
  String plaintext,
  String associatedData,
  String sealed,
});

/// RFC 8439 and the XChaCha draft seal the same plaintext.
const String _sunscreen =
    '4c616469657320616e642047656e746c656d656e206f662074686520636c6173'
    '73206f66202739393a204966204920636f756c64206f6666657220796f75206f'
    '6e6c79206f6e652074697020666f7220746865206675747572652c2073756e73'
    '637265656e20776f756c642062652069742e';

const String _sunscreenKey =
    '808182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d9e9f';

/// The published answers of ciphers 1 to 3.
const List<SealKnownAnswer> sealKnownAnswers = [
  (
    source: 'McGrew and Viega, "The Galois/Counter Mode of Operation", test case 13',
    cipherId: 1,
    key: '0000000000000000000000000000000000000000000000000000000000000000',
    nonce: '000000000000000000000000',
    plaintext: '',
    associatedData: '',
    sealed: '530f8afbc74536b9a963b4f1c4cb738b',
  ),
  (
    source: 'McGrew and Viega, "The Galois/Counter Mode of Operation", test case 16',
    cipherId: 1,
    key: 'feffe9928665731c6d6a8f9467308308feffe9928665731c6d6a8f9467308308',
    nonce: 'cafebabefacedbaddecaf888',
    plaintext:
        'd9313225f88406e5a55909c5aff5269a86a7a9531534f7da2e4c303d8a318a72'
        '1c3c0c95956809532fcf0e2449a6b525b16aedf5aa0de657ba637b39',
    associatedData: 'feedfacedeadbeeffeedfacedeadbeefabaddad2',
    sealed:
        '522dc1f099567d07f47f37a32a84427d643a8cdcbfe5c0c97598a2bd2555d1aa'
        '8cb08e48590dbb3da7b08b1056828838c5f61e6393ba7a0abcc9f662'
        '76fc6ece0f4e1768cddf8853bb2d551b',
  ),
  (
    source: 'RFC 8439, section 2.8.2',
    cipherId: 2,
    key: _sunscreenKey,
    nonce: '070000004041424344454647',
    plaintext: _sunscreen,
    associatedData: '50515253c0c1c2c3c4c5c6c7',
    sealed:
        'd31a8d34648e60db7b86afbc53ef7ec2a4aded51296e08fea9e2b5a736ee62d6'
        '3dbea45e8ca9671282fafb69da92728b1a71de0a9e060b2905d6a5b67ecd3b36'
        '92ddbd7f2d778b8c9803aee328091b58fab324e4fad675945585808b4831d7bc'
        '3ff4def08e4b7a9de576d26586cec64b6116'
        '1ae10b594f09e26a7e902ecbd0600691',
  ),
  (
    source: 'draft-irtf-cfrg-xchacha-03, appendix A.3.1',
    cipherId: 3,
    key: _sunscreenKey,
    nonce: '404142434445464748494a4b4c4d4e4f5051525354555657',
    plaintext: _sunscreen,
    associatedData: '50515253c0c1c2c3c4c5c6c7',
    sealed:
        'bd6d179d3e83d43b9576579493c0e939572a1700252bfaccbed2902c21396cbb'
        '731c7f1b0b4aa6440bf3a82f4eda7e39ae64c6708c54c216cb96b72e1213b452'
        '2f8c9ba40db5d945b11b69b982c1bb9e3f3fac2bc369488f76b2383565d3fff9'
        '21f9664c97637da9768812f615c68b13b52e'
        'c0875924c1c7987947deafd8780acf49',
  ),
];

/// For ciphers 1 to 3, chunk 0 of the object of 4,096 bytes in the vectors of
/// the seal format: its chunk key, and the SHA-256 of the sealed chunk.
const Map<int, ({String key, String sha256})> sealChunkAnswers = {
  1: (
    key: 'cd24d219946e404f02c4f904b0bbde18052344291894c3c16b6dbcdeb75283b2',
    sha256: '21117f44f1bbc66d6f566965c2f5e5a4652f42a967fed32ba606444c04a65709',
  ),
  2: (
    key: '428c2079b7271d9034855fa5adeeed9a7b77f0dcd17b42756e70320d44a2f4d3',
    sha256: 'd20f7075d7873034e01d87aaddd8c81e580d1e355270b06b3e1c17917bed7d12',
  ),
  3: (
    key: '9fda02de932e1ed82df4218ec53f5a1f25778b8a38611c5d63d97ae139fb6cca',
    sha256: '7cc66ca41461c36247028aa0434962574782f19f7f4b8c38aa1036d8aab9ddb6',
  ),
};

/// HMAC-SHA-256 by RFC 4231, test case 2. The key and the data are text.
const ({String key, String data, String mac}) hmacAnswer = (
  key: 'Jefe',
  data: 'what do ya want for nothing?',
  mac: '5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843',
);

/// HKDF-SHA-256 by RFC 5869, test case 1: the first 32 bytes of its output.
const ({String salt, String ikm, String info, String output}) hkdfAnswer = (
  salt: '000102030405060708090a0b0c',
  ikm: '0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b',
  info: 'f0f1f2f3f4f5f6f7f8f9',
  output: '3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf',
);
