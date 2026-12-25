/// Resolves encryption keys for file operations.
///
/// The app provides the implementation backed by its own data store.
/// The resolver maps a storage key to an encryption key.
///
/// ## How it works
///
/// The `EncryptedBackend` calls [resolveKey] with the full
/// storage key string (e.g. "user/u1/photos/sunset"). The resolver
/// decides how to interpret the key — it might parse it to read an
/// entity ID, or use a fixed key for all files, or anything else.
///
/// This is maximally flexible: the resolver is not coupled to any
/// particular key format or database schema.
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
///     // Parse the entity ID from the key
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
///   void clearCache() {} // This resolver keeps no key.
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
  /// For two storage keys that share one encryption key, return the same object,
  /// or two objects that are equal by `==`. A move between them is then a rename.
  /// Two lists with the same bytes are not equal by `==`, so with those a move
  /// decrypts the object and encrypts it again.
  ///
  /// Returns the encryption key, or null if encryption is not available
  /// for this key. The return type is `Object?` on purpose — cellar
  /// doesn't care what kind of key your `ObjectEncryptor` expects.
  Future<Object?> resolveKey(String storageKey);

  /// Forget the cached keys (call on a user lock or switch); a resolver that
  /// keeps none returns at once.
  void clearCache();
}
