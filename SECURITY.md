# Security Policy

Covers the `cellar` core (the Flutter front door has its own policy at [whuppi/cellar_flutter](https://github.com/whuppi/cellar_flutter/blob/dev/SECURITY.md)).

## Reporting a vulnerability

Report privately via [GitHub Security Advisories](https://github.com/whuppi/cellar/security/advisories/new). Do not open a public issue.

## What's in scope

- **The encryption layer misbehaving** — cellar makes the format of an encrypted object, over the cipher (`SealCipher`) and the wrapping keys that the caller gives it. An `ObjectEncryptor` of the caller only reads the objects that it encrypted itself. If cellar ever writes plaintext where the configuration said encrypt, returns ciphertext as if it were plaintext instead of throwing `EncryptionKeyMissingError`, or skips the check of a chunk on a read path, that's a security report.

- **An encrypted object that does not hold against a person with the stored files** — the encryption layer is built against a person who can read and change the files or the browser database of a store and has no wrapping key. If such a person can read the bytes of an encrypted object, or can make a read return bytes that were not written under that key, that's a security report. The limits by design are not: see [What a sealed store does not protect](docs/ARCHITECTURE.md#15-what-a-sealed-store-does-not-protect).

- **Tenant scoping leaks** — `keyPrefix` is a tenant boundary. Any operation that lets one scoped cellar read, list, or overwrite another scope's objects (other than the documented `clearBucket` cross-tenant clear) is a security issue.

- **Key-grammar bypass** — the key validator exists to make path traversal impossible. A key or prefix that reaches the filesystem with `..`, absolute segments, or Windows-reserved names got past a security control.

## What's NOT in scope

- **Crashes or hangs from corrupted stored data** — these are bugs, not vulnerabilities. Report them as [regular issues](https://github.com/whuppi/cellar/issues).

- **The strength of your crypto** — the cipher, the wrapping keys and the place where they are kept are the caller's. A weak `SealCipher` or `ObjectEncryptor` implementation is not a cellar vulnerability. Report a fault in the cipher of `cellar_ciphers` to [that package](https://github.com/whuppi/cellar_ciphers), privately in the same way.

- **Availability and unencrypted data, against a person with the stored files** — whoever can change the files of a store can delete objects and make reads fail, and can read and change everything that is not encrypted. cellar stores app-private data where the caller points it, and the system guards that place.

- **Network attacks** — cellar makes no network requests; a remote backend you implement owns its own transport security.

## What the encryption layer does not cover

Keys, content types, your own metadata, sizes and dates are stored in the clear. So are the bucket's state record and everything in a volume. A handle from `materialize(decrypt: true)` is a plain file until its `dispose()`, or, after a crash, until the bucket is next opened with its encryption. Whoever can change the store can delete an object, or put back an older version of it with its record, and cellar does not detect the older version.

An encrypted object is bound to the name of its bucket and to its storage key. Put under another storage key or into another bucket, it does not decrypt, and the read throws `EncryptionKeyRejectedError`. The binding does not name the store: two stores that are opened with one wrapping key can exchange the objects of one bucket name and one storage key. It also does not cover an object that the caller's `ObjectEncryptor` reads. While a cellar has an `encryptorFormat`, such an object can be put under any storage key, and the read returns what that encryptor accepts.

The seal format has the whole list: [What a sealed store does not protect](docs/ARCHITECTURE.md#15-what-a-sealed-store-does-not-protect).

## Operational notes (known, accepted)

- **CI runs Chrome with `--no-sandbox`** — standard for CI runners (no SUID sandbox available); only the repo's own test suites are ever loaded, and the runner is ephemeral.

- **A store that cannot coordinate its instances is used as one instance** — writes to one key at the same time are safe within a process, across isolates and processes on one folder, and across tabs in a secure context. A network filesystem with no file locks, and a page served over plain http (no Web Locks), have no such coordination: cellar says so once through `onNotice`, and two instances writing there at the same time are the caller's to prevent.

## Response

Valid reports are fixed and shipped as patch versions.
