import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/src/encryption/cipher_suite.dart';
import 'package:meta/meta.dart';

/// The bucket and the storage key of one object.
final class ObjectPlace {
  /// The place of the object at [key] in [bucket].
  const ObjectPlace({required this.bucket, required this.key});

  /// The bucket's name.
  final String bucket;

  /// The storage key, as the encryption layer receives it.
  final String key;
}

/// A key that seals the data keys of objects, with the id stored beside each
/// object it sealed.
final class WrappingKey {
  /// A wrapping key from 32 bytes; cellar imports them into the suite in use.
  ///
  /// The key keeps a copy of [keyBytes]. Throws [ArgumentError] for another
  /// length, and for an [id] outside its rule.
  WrappingKey.fromBytes(this.id, Uint8List keyBytes)
    : keyBytes = Uint8List.fromList(keyBytes),
      suite = null,
      suiteKey = null {
    _check();
  }

  /// A wrapping key the application imported into [suite] itself, for a key
  /// that must not be in memory as bytes.
  ///
  /// Throws [ArgumentError] for an [id] outside its rule.
  WrappingKey.fromSuiteKey(
    this.id,
    CipherSuite this.suite,
    SuiteKey this.suiteKey,
  ) : keyBytes = null {
    _check();
  }

  /// The id stored in clear in every grant: 1 to 40 of `A-Z a-z 0-9 . _ -`.
  final String id;

  /// The 32 bytes of the key, or null when the application imported it.
  @internal
  final Uint8List? keyBytes;

  /// The suite [suiteKey] belongs to, or null for a key given as bytes.
  @internal
  final CipherSuite? suite;

  /// The key the application imported, or null for a key given as bytes.
  @internal
  final SuiteKey? suiteKey;

  static final RegExp _idRule = RegExp(r'^[A-Za-z0-9._-]{1,40}$');

  void _check() {
    if (!_idRule.hasMatch(id)) {
      throw ArgumentError.value(
        id,
        'id',
        'a wrapping key id is 1 to 40 of A-Z a-z 0-9 . _ -',
      );
    }
    final keyBytes = this.keyBytes;
    if (keyBytes != null && keyBytes.length != 32) {
      throw ArgumentError.value(
        keyBytes.length,
        'keyBytes',
        'a wrapping key is 32 bytes',
      );
    }
  }

  @override
  String toString() => 'WrappingKey($id)';
}

/// The application's wrapping keys, asked at every sealed write and read.
///
/// Answer null when a place has no key now: a locked profile, a signed-out
/// user. The call then throws `EncryptionKeyMissingError` and leaves the store
/// as it was.
abstract interface class WrappingKeys {
  /// One wrapping key for every place.
  factory WrappingKeys.single(WrappingKey wrappingKey) = _SingleWrappingKey;

  /// [current] for writes, and [retired] keys that still open what they
  /// sealed.
  ///
  /// Throws [ArgumentError] when two of them share an id.
  factory WrappingKeys.ring({
    required WrappingKey current,
    Iterable<WrappingKey> retired,
  }) = _WrappingKeyRing;

  /// The wrapping key a new object at [place] is sealed under, or null.
  FutureOr<WrappingKey?> current(ObjectPlace place);

  /// The wrapping key with [id] for the object at [place], or null.
  FutureOr<WrappingKey?> withId(String id, ObjectPlace place);
}

final class _SingleWrappingKey implements WrappingKeys {
  _SingleWrappingKey(this._key);

  final WrappingKey _key;

  @override
  WrappingKey? current(ObjectPlace place) => _key;

  @override
  WrappingKey? withId(String id, ObjectPlace place) =>
      id == _key.id ? _key : null;
}

final class _WrappingKeyRing implements WrappingKeys {
  _WrappingKeyRing({
    required WrappingKey current,
    Iterable<WrappingKey> retired = const [],
  }) : _current = current {
    for (final key in [current, ...retired]) {
      if (_byId.containsKey(key.id)) {
        throw ArgumentError('two wrapping keys have the id "${key.id}"');
      }
      _byId[key.id] = key;
    }
  }

  final WrappingKey _current;
  final Map<String, WrappingKey> _byId = {};

  @override
  WrappingKey? current(ObjectPlace place) => _current;

  @override
  WrappingKey? withId(String id, ObjectPlace place) => _byId[id];
}
