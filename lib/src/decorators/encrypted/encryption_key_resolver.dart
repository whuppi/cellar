/// Gives the encryption keys of objects that an earlier release of your app
/// encrypted: the key resolver of an `EncryptorFormat`.
///
/// cellar asks it when it reads such an object, with the whole storage key (for
/// example "user/u1/photos/sunset"). An object that cellar encrypts now has its
/// wrapping key from `WrappingKeys`.
///
/// ## Example implementation
///
/// ```dart
/// class MyKeyResolver implements EncryptionKeyResolver {
///   MyKeyResolver(this.db);
///
///   final MyDatabase db;
///
///   @override
///   Future<Object?> resolveKey(String storageKey) async {
///     // Parse the entity ID from the storage key
///     final parts = storageKey.split('/');
///     if (parts.length < 4) return null;
///     final entityId = parts[3];
///
///     // Look up encryption key from database
///     final entity = await db.findEntity(entityId);
///     return entity?.encryptionKey;
///   }
///
///   @override
///   void clearCache() {} // This resolver caches nothing.
/// }
/// ```
///
/// No 2.x release adds a member or a parameter here. A new ability is a new
/// capability, or a second interface that extends this one.
//
// DESIGN NOTE — the resolver takes the full key string, not parsed parts.
//
// The old API split keys into domain/entityId/purpose and passed those
// as separate params. That coupled the resolver to a specific key format.
// Now it gets the raw string and decides how to interpret it. An app
// that uses "user/u1/photos/sunset" can parse on "/", an app that uses
// UUIDs as flat keys can look them up directly. The package doesn't care.
abstract interface class EncryptionKeyResolver {
  /// Resolve the encryption key for a storage key.
  ///
  /// [storageKey] is the full key string as it reaches the backend
  /// (e.g. `"user/u1/photos/sunset"`).
  ///
  /// Returns the encryption key, or null if encryption is not available
  /// for this storage key. The return type is `Object?` on purpose — cellar
  /// doesn't care what kind of encryption key your `ObjectEncryptor`
  /// expects.
  Future<Object?> resolveKey(String storageKey);

  /// Forgets the cached encryption keys. cellar never calls it: call it yourself
  /// when a user locks the app or another user signs in. A resolver that caches
  /// nothing returns at once.
  void clearCache();
}
