import 'dart:async';
import 'dart:typed_data';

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
///
/// The bytes are 32 uniformly random bytes: never a password or a hash of one.
/// Use them for nothing but cellar. They are in your application's memory for
/// as long as you answer them.
final class WrappingKey {
  /// A wrapping key named [id] from the 32 bytes of [keyBytes].
  ///
  /// Throws [ArgumentError] for an [id] that does not match
  /// `^[A-Za-z0-9][A-Za-z0-9._-]{0,39}$`, and for bytes that are not 32.
  WrappingKey(this.id, Uint8List keyBytes)
    : keyBytes = Uint8List.fromList(keyBytes) {
    _check();
  }

  /// The id stored in clear beside every data key this key wraps. It is
  /// untrusted text when it is read back: never use it as a path.
  final String id;

  /// A copy of the 32 bytes of the key.
  @internal
  final Uint8List keyBytes;

  static final RegExp _idRule = RegExp(r'^[A-Za-z0-9][A-Za-z0-9._-]{0,39}$');

  void _check() {
    if (!_idRule.hasMatch(id)) {
      throw ArgumentError.value(
        id,
        'id',
        'a wrapping key id is 1 to 40 of A-Z a-z 0-9 . _ -, and begins with a '
            'letter or a digit',
      );
    }
    if (keyBytes.length != 32) {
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
/// Answer null when a place has no wrapping key now: a locked profile, a signed-out
/// user. The call then throws `EncryptionKeyMissingError` and leaves the store
/// as it was.
///
/// No 2.x release adds a member or a parameter here. A new ability is a new
/// capability, or a second interface that extends this one.
abstract interface class WrappingKeys {
  /// One wrapping key for every place.
  ///
  /// Every place is served by these keys, so whoever holds one of them can
  /// write objects at every place.
  factory WrappingKeys.single(WrappingKey wrappingKey) = _SingleWrappingKey;

  /// [current] for writes, and [retired] keys for reads alone.
  ///
  /// A retired key still opens the data keys it wrapped, and wraps no new one.
  ///
  /// Every place is served by these keys, so whoever holds one of them can
  /// write objects at every place.
  ///
  /// Throws [ArgumentError] when two of them share an id.
  factory WrappingKeys.ring({
    required WrappingKey current,
    Iterable<WrappingKey> retired,
  }) = _WrappingKeyRing;

  /// The wrapping key a new object at [place] is sealed under, or null.
  FutureOr<WrappingKey?> current(ObjectPlace place);

  /// The wrapping key with [id] for the object at [place], or null.
  ///
  /// This answer is a security decision. The id comes from the object's
  /// record, which anyone who can write the store can write. Answer a
  /// wrapping key only if it is allowed to seal objects at [place]; a source that
  /// answers by id alone lets every holder of one of its keys write objects
  /// that read as valid at every place it serves.
  ///
  /// While a cellar is open, an [id] names the same key bytes at a place. Give
  /// another key another id. A read can keep the chunk keys that an earlier
  /// answer opened, so after other bytes under the same id it is undefined which
  /// of the two a read goes by, until the cellar is disposed or this answers
  /// null for the id.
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
