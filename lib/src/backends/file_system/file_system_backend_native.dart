import 'dart:convert';
import 'dart:io' show FileSystemException;
import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/src/backends/file_system/os/file_system_os.dart';
import 'package:cellar/src/backends/file_system/os/windows_file_system_os.dart';
import 'package:cellar/src/core/database_file.dart';
import 'package:cellar/src/core/database_file_host.dart';
import 'package:cellar/src/core/durability.dart';
import 'package:cellar/src/core/storage_backend.dart';
import 'package:cellar/src/core/dispose_guard.dart';
import 'package:cellar/src/core/errors.dart';
import 'package:cellar/src/core/materialized_file.dart';
import 'package:cellar/src/core/object_info.dart';
import 'package:cellar/src/core/write_options.dart';

/// Native filesystem [StorageBackend]; every file operation goes through
/// the [FileSystemOs] port, whose default implementation uses `dart:io`.
///
/// Keys are `/`-separated paths resolved relative to a base directory:
/// `"device/model/abc/gguf"` → `"{baseDir}/device/model/abc/gguf"`.
///
/// Per-object metadata (content type, custom metadata) lives in sibling
/// `.meta.json` sidecar files next to each object. Sidecars travel with
/// the body on `copy`; no external database is involved.
///
/// `dart:io` only — this class never compiles on web. The web build
/// gets the throwing stub via the conditional re-export in
/// `file_system_backend.dart` (the plain-named switch is the import point).
///
/// ## Per-OS behavior
///
/// This class is OS-blind. Everything that differs between operating
/// systems (delete-while-open semantics, rename-over rules, backup
/// exclusion) goes through the [FileSystemOs] seam — common behavior in
/// [DefaultFileSystemOs], one subclass per OS overriding only its own
/// quirk. Inject a specific OS in tests to exercise its paths anywhere.
///
/// ## iCloud / Time Machine backup exclusion
///
/// Passing `osBackup: false` excludes `_baseDir` from the platform
/// backup: `kCFURLIsExcludedFromBackupKey` via CFURL on iOS (in-
/// sandbox — process spawning is forbidden there), `tmutil addexclusion`
/// on macOS (the supported Time Machine mechanism). On Android / Linux /
/// Windows the flag is a no-op. Applied lazily on the first write —
/// there's no async setup step in the constructor.
class FileSystemBackend
    with DisposeGuard
    implements StorageBackend, DatabaseFileHost {
  /// Create a backend rooted at `baseDir`.
  ///
  /// [osBackup] (default `true`) controls whether the directory
  /// participates in OS backup (iCloud on iOS, Time Machine on macOS).
  /// Pass `false` for buckets whose contents are regenerable (cache,
  /// scratch) so they don't waste the user's backup quota. No-op on
  /// platforms without the concept.
  /// [durability] is what a power cut may take back from a write; see
  /// [Durability].
  /// [os] overrides the per-OS behavior seam — tests inject a specific
  /// OS to exercise its paths on any machine.
  /// [tempName] supplies the 16 hex characters that name each write temp;
  /// tests fix it, the default is random.
  FileSystemBackend(
    this._baseDir, {
    bool osBackup = true,
    this.durability = Durability.relaxed,
    FileSystemOs? os,
    String Function()? tempName,
  }) : _osBackup = osBackup,
       _os = os ?? FileSystemOs.current(),
       _tempName = tempName ?? _randomTempName;

  /// Suffix marking Windows delete-while-open leftovers — see
  /// [WindowsFileSystemOs], the quirk's home.
  static const String tombstoneSuffix = WindowsFileSystemOs.tombstoneSuffix;

  /// Suffix for in-flight write temp files. A body is filled into a temp
  /// and renamed over the destination only when it is whole, so a failed
  /// or interrupted write never leaves a readable partial object.
  /// Filtered from listings like tombstones; a crash leftover is removed
  /// by [sweepTombstones] once it is a day old.
  static const String writeTempSuffix = '.cellar_write.';

  static const Duration _writeTempMaxAge = Duration(days: 1);

  static final Random _random = Random.secure();

  static String _randomTempName() => [
    for (var i = 0; i < 8; i++)
      _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ].join();

  @override
  String get disposeLabel => 'FileSystemBackend';

  /// What a power cut may take back from this backend's writes.
  final Durability durability;

  final String _baseDir;
  final bool _osBackup;
  final FileSystemOs _os;
  final String Function() _tempName;
  bool _osBackupApplied = false;

  String _file(String key) => '$_baseDir/$key';
  String _metaFile(String key) => '$_baseDir/$key.meta.json';

  /// The folder that holds [path]: everything before its last separator
  /// (`\` counts on Windows paths).
  String _parentOf(String path) {
    final slash = path.lastIndexOf('/');
    final backslash = path.lastIndexOf('\\');
    final cut = slash > backslash ? slash : backslash;
    if (cut < 0) return '.';
    if (cut == 0) return path.substring(0, 1);
    return path.substring(0, cut);
  }

  /// Apply the backup exclusion if needed. Called lazily from the first
  /// write so the constructor stays sync. Idempotent.
  ///
  /// Only does work when `osBackup: false` was passed AND the OS has a
  /// backup mechanism. Everywhere else this is a no-op marker flip.
  Future<void> _ensureBackupAttribute() async {
    if (_osBackupApplied) return;
    _osBackupApplied = true;

    // Backup is allowed (default) — nothing to do. OSes without the
    // concept answer false from the seam's default implementation.
    if (_osBackup) return;

    var created = const <String>[];
    try {
      created = await _os.createFolder(_baseDir);
      await _os.excludeFromBackup(_baseDir);
    } catch (_) {
      // Best-effort: never fail a write because the backup flag couldn't
      // be set. The dev gets the safe (backed-up) outcome instead.
    }
    await _flushCreated(created);
  }

  /// Flushes the parent of each folder in [created], so the new folders'
  /// own entries are on the disk.
  Future<void> _flushCreated(List<String> created) =>
      _flushFolders({for (final folder in created) _parentOf(folder)});

  /// Flushes [folders] at the bucket's level, skipping any that is gone:
  /// a folder a delete removed has no entries left to flush.
  Future<void> _flushFolders(Set<String> folders) async {
    final present = [
      for (final folder in folders)
        if (await _os.folderExists(folder)) folder,
    ];
    if (present.isEmpty) return;
    await _os.flush(files: const [], folders: present, level: durability);
  }

  /// Sweep up tombstone files (Windows delete-while-open leftovers) and
  /// write temps that a crash left behind and that are over a day old.
  /// Safe to call any time; a write in flight is never that old.
  Future<void> sweepTombstones() async {
    checkNotDisposed();
    await _os.sweepTombstones(_baseDir);
    await _sweepWriteTemps();
  }

  Future<void> _sweepWriteTemps() async {
    if (!await _os.folderExists(_baseDir)) return;
    final cutoff = DateTime.now().subtract(_writeTempMaxAge);
    final temps = [
      await for (final entry in _os.listFolder(_baseDir, recursive: true))
        if (entry.isFile && entry.path.contains(writeTempSuffix)) entry.path,
    ];
    for (final path in temps) {
      final facts = await _os.statFile(path);
      if (facts != null && facts.modified.isBefore(cutoff)) {
        await _os.deleteFile(path);
      }
    }
  }

  /// Fills a temp beside [path], flushes it, renames it over [path] and
  /// flushes the folders, so the call returns only when the new body is
  /// stored to the bucket's [durability]. The folder of [path] is created
  /// first, and the parent of each folder that creates is flushed with it.
  ///
  /// The temp's data is flushed before the rename: otherwise the rename can
  /// reach the disk first and leave a short or empty body under the key.
  ///
  /// A failure before the rename removes the temp and leaves [path] as it
  /// was. A flush that fails is never retried: the write has failed, and the
  /// kernel may have dropped the data it could not write.
  Future<void> _replaceBody(
    String path,
    Future<void> Function(String tempPath) fill,
  ) async {
    final folder = _parentOf(path);
    final created = await _os.createFolder(folder);
    final temp = '$path$writeTempSuffix${_tempName()}';
    try {
      await fill(temp);
      await _os.flush(files: [temp], folders: const [], level: durability);
      await _os.renameOver(temp, path);
      await _os.flush(
        files: const [],
        folders: {folder, for (final c in created) _parentOf(c)}.toList(),
        level: durability,
      );
    } catch (_) {
      try {
        await _os.deleteFile(temp);
      } on FileSystemException {
        // The failure being reported is the write's; a temp that cannot be
        // removed now is removed by the sweep at the next open.
      }
      rethrow;
    }
  }

  // ── Write ──

  @override
  Future<void> writeStream(
    String key,
    Stream<List<int>> byteStream, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    checkNotDisposed();
    await _ensureBackupAttribute();
    final file = _file(key);

    // A stream that errors (or a crash) must never leave a readable
    // partial object at the key — a torn cache fill or interrupted upload
    // would otherwise be served as complete.
    await _replaceBody(file, (temp) async {
      final sink = await _os.openWrite(temp);
      var bytesWritten = 0;
      try {
        await for (final chunk in byteStream) {
          sink.add(chunk);
          bytesWritten += chunk.length;
          options.onProgress?.call(bytesWritten, null);
        }
        await sink.close();
      } catch (_) {
        try {
          await sink.close();
        } on FileSystemException {
          // The sink may already be broken; removing the temp is what
          // matters.
        }
        rethrow;
      }
    });
    await _writeMeta(key, options.contentType, options.metadata);
  }

  @override
  Future<void> write(
    String key,
    Uint8List bytes, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    checkNotDisposed();
    await _ensureBackupAttribute();
    final file = _file(key);
    await _replaceBody(file, (temp) => _os.writeFile(temp, bytes));
    await _writeMeta(key, options.contentType, options.metadata);
  }

  // ── Read ──

  @override
  Stream<List<int>> readStream(String key) async* {
    checkNotDisposed();
    final file = _file(key);
    if (!await _os.fileExists(file)) throw FileNotFoundError(key);
    yield* _os.openRead(file);
  }

  @override
  Future<Uint8List> read(String key) async {
    checkNotDisposed();
    try {
      return await _os.readFile(_file(key));
    } on FileSystemException {
      // Subtype varies by substrate (PathNotFoundException on the real
      // filesystem, base FileSystemException on dart:io-compatible
      // stand-ins) — decide not-found by existence, then rethrow.
      if (!await _os.fileExists(_file(key))) throw FileNotFoundError(key);
      rethrow;
    }
  }

  @override
  Future<Uint8List> readRange(
    String key, {
    required int start,
    required int length,
  }) async {
    checkNotDisposed();
    try {
      return await _os.readFileRange(_file(key), start: start, length: length);
    } on FileSystemException {
      // Same substrate-varying subtype as in read() — decide by existence.
      if (!await _os.fileExists(_file(key))) throw FileNotFoundError(key);
      rethrow;
    }
  }

  // ── Metadata ──

  @override
  Future<ObjectInfo?> head(String key) async {
    checkNotDisposed();
    final stat = await _os.statFile(_file(key));
    if (stat == null) return null;
    final meta = await _readMeta(key);
    return ObjectInfo(
      key: key,
      size: stat.size,
      // Tolerate a corrupt sidecar: non-string values degrade to absent
      // instead of throwing a TypeError out of head().
      contentType: meta?['contentType'] is String
          ? meta!['contentType'] as String
          : null,
      metadata: _castMetadata(meta?['metadata']),
      lastModified: stat.modified.toUtc(),
    );
  }

  @override
  Future<bool> exists(String key) {
    checkNotDisposed();
    return _os.fileExists(_file(key));
  }

  // ── Delete ──

  @override
  Future<void> delete(String key) async {
    checkNotDisposed();
    final file = _file(key);
    final meta = _metaFile(key);
    final existed = await _os.fileExists(file) || await _os.fileExists(meta);
    await _os.deleteFile(file);
    await _os.deleteFile(meta);
    // Without this flush a returned delete can come back after a power cut.
    if (existed) await _flushFolders({_parentOf(file)});
  }

  @override
  Future<void> deletePrefix(String prefix) async {
    checkNotDisposed();
    // Empty prefix = wipe everything — but delete the CHILDREN, never
    // the base directory itself: the root carries OS attributes (the
    // backup exclusion) that a delete-and-recreate would silently lose.
    // Each folder that lost an entry is flushed once, after every delete,
    // so a returned delete cannot come back after a power cut.
    final changed = <String>{};
    if (prefix.isEmpty) {
      if (await _os.folderExists(_baseDir)) {
        await for (final entry in _os.listFolder(_baseDir, recursive: false)) {
          if (entry.isFile) {
            await _os.deleteFile(entry.path);
            changed.add(_parentOf(entry.path));
          } else {
            await _deleteSubtree(entry.path, changed);
          }
        }
      }
      await _flushFolders(changed);
      return;
    }
    // '/'-terminated prefixes map exactly to a directory subtree —
    // recursive delete fast path.
    if (prefix.endsWith('/')) {
      await _deleteSubtree('$_baseDir/$prefix', changed);
      await _flushFolders(changed);
      return;
    }
    // Bare prefix — RAW semantics: the object at `prefix` itself, the
    // subtree under `prefix/`, and every sibling entry sharing the
    // partial segment (photos → photos_old/, photos2, photos2.meta.json).
    final parent =
        '$_baseDir/${prefix.substring(0, prefix.lastIndexOf('/') + 1)}';
    if (!await _os.folderExists(parent)) return;
    final fullPrefix = _keyForm('$_baseDir/$prefix');
    await for (final entry in _os.listFolder(parent, recursive: false)) {
      if (!_keyForm(entry.path).startsWith(fullPrefix)) continue;
      if (entry.isFile) {
        await _os.deleteFile(entry.path);
        changed.add(_parentOf(entry.path));
      } else {
        await _deleteSubtree(entry.path, changed);
      }
    }
    await _flushFolders(changed);
  }

  /// Recursive directory delete honoring Windows tombstones: try the fast
  /// whole-tree delete; when held files block it (Windows), fall back to
  /// per-file safe deletes and a best-effort rmdir. Adds to [changed] every
  /// folder whose entries changed: [dir]'s parent, and each folder that
  /// lost a file when the fallback ran.
  Future<void> _deleteSubtree(String dir, Set<String> changed) async {
    if (!await _os.folderExists(dir)) return;
    final parent = _parentOf(
      dir.endsWith('/') ? dir.substring(0, dir.length - 1) : dir,
    );
    changed.add(parent);
    try {
      await _os.deleteFolder(dir, recursive: true);
      return;
    } on FileSystemException {
      // Fall through to per-file deletion with tombstone fallback.
    }
    await for (final entry in _os.listFolder(dir, recursive: true)) {
      if (entry.isFile) {
        await _os.deleteFile(entry.path);
        changed.add(_parentOf(entry.path));
      }
    }
    try {
      await _os.deleteFolder(dir, recursive: true);
    } on FileSystemException {
      // Some files may have been tombstoned and still hold the dir open.
      // Sweep will pick them up later.
    }
  }

  // ── List ──

  @override
  Future<List<ObjectInfo>> list(String prefix) async {
    checkNotDisposed();
    final keys = await _listKeys(prefix);
    final results = <ObjectInfo>[];
    for (final key in keys) {
      final info = await head(key);
      if (info != null) results.add(info);
    }
    return results;
  }

  // ── Copy ──

  @override
  Future<void> copy(String sourceKey, String destKey) async {
    checkNotDisposed();
    final dest = _file(destKey);
    final source = _file(sourceKey);
    await _replaceBody(dest, (temp) => _os.copyFile(source, temp));
    final srcMeta = _metaFile(sourceKey);
    if (await _os.fileExists(srcMeta)) {
      await _os.copyFile(srcMeta, _metaFile(destKey));
    }
  }

  // ── Metadata update ──

  @override
  Future<void> updateMetadata(
    String key, {
    String? contentType,
    Map<String, String> metadata = const {},
  }) async {
    checkNotDisposed();
    await _writeMeta(key, contentType, metadata);
  }

  // ── Internal: metadata sidecar ──

  Future<void> _writeMeta(
    String key,
    String? contentType,
    Map<String, String> metadata,
  ) async {
    if (contentType == null && metadata.isEmpty) {
      await _os.deleteFile(_metaFile(key));
      return;
    }
    final metaFile = _metaFile(key);
    await _os.createFolder(_parentOf(metaFile));
    await _os.writeFile(
      metaFile,
      utf8.encode(
        jsonEncode({'contentType': contentType, 'metadata': metadata}),
      ),
    );
    await _os.flush(files: [metaFile], folders: const [], level: durability);
  }

  Future<Map<String, dynamic>?> _readMeta(String key) async {
    final metaFile = _metaFile(key);
    if (!await _os.fileExists(metaFile)) return null;
    try {
      return jsonDecode(utf8.decode(await _os.readFile(metaFile)))
          as Map<String, dynamic>;
    } catch (_) {
      // Sidecar holds derived metadata; the body is the source of truth.
      // Delete the unparseable sidecar so the next write rebuilds it
      // cleanly, and treat this read as if no metadata existed.
      try {
        await _os.deleteFile(metaFile);
      } on FileSystemException {
        // Sidecar cleanup is best-effort; the next write overwrites it.
      }
      return null;
    }
  }

  Map<String, String> _castMetadata(Object? raw) {
    // Validate eagerly. A lazy `.cast<String, String>()` view would throw
    // a TypeError at some distant read site the first time a corrupt
    // sidecar carries a non-string value; dropping bad entries here keeps
    // corruption degradation local, like the rest of the sidecar handling.
    if (raw is! Map) return const {};
    return {
      for (final entry in raw.entries)
        if (entry.key is String && entry.value is String)
          entry.key as String: entry.value as String,
    };
  }

  // ── Internal: key listing (excludes .meta.json sidecars + tombstones) ──

  /// Platform path → key form. Directory.list returns `\`-separated
  /// paths on Windows; keys are always `/`-separated (the grammar forbids
  /// `\`), so both prefix filtering and key reconstruction compare in
  /// key form.
  String _keyForm(String path) => path.replaceAll('\\', '/');

  bool _isUserFile(String path) {
    if (path.endsWith('.meta.json')) return false;
    if (path.contains(tombstoneSuffix)) return false;
    if (path.contains(writeTempSuffix)) return false;
    return true;
  }

  Future<List<String>> _listKeys(String prefix) async {
    // RAW string-prefix contract: walk the deepest directory that fully
    // contains every candidate (the prefix's last full segment), filter by
    // raw path prefix. One pass covers subtree keys ('photos/'), siblings
    // sharing a partial segment ('photos' matching photos_old/x, photos2),
    // and arbitrarily deep keys under either.
    final parent =
        '$_baseDir/${prefix.substring(0, prefix.lastIndexOf('/') + 1)}';
    if (!await _os.folderExists(parent)) return [];
    final fullPrefix = _keyForm('$_baseDir/$prefix');
    final keys = <String>[];
    await for (final entry in _os.listFolder(parent, recursive: true)) {
      final path = _keyForm(entry.path);
      if (entry.isFile && path.startsWith(fullPrefix) && _isUserFile(path)) {
        keys.add(path.substring(fullPrefix.length - prefix.length));
      }
    }
    return keys;
  }

  // ── Materialize ──

  /// Materialize on the local filesystem.
  ///
  /// This backend stores raw bytes and knows nothing about encryption —
  /// the [decrypt] flag is accepted for interface compliance but has no
  /// effect here. When an `EncryptedBackend` wraps this backend it
  /// intercepts [materialize] and applies the decrypt semantics BEFORE
  /// delegating. Callers holding a bare [FileSystemBackend] always get the
  /// raw on-disk bytes back.
  @override
  Future<MaterializedFile> materialize(
    String key, {
    bool decrypt = true,
    bool exclusive = false,
  }) async {
    checkNotDisposed();
    final file = _file(key);
    if (!await _os.fileExists(file)) {
      throw FileNotFoundError(key);
    }

    if (!exclusive) {
      // Shared access — return the original path. Zero copy.
      return MaterializedFile(
        localPath: file,
        key: key,
        release: () async {}, // no-op — original stays
      );
    }

    // Exclusive — copy to a temp file the caller owns.
    final tempDir = await _os.createTempFolder('cellar_');
    final tempFile = '$tempDir/${file.split('/').last}';
    await _os.copyFile(file, tempFile);

    return MaterializedFile(
      localPath: tempFile,
      key: key,
      release: () async {
        // Best-effort: an undeletable temp is orphaned in systemTemp,
        // which the OS reclaims.
        try {
          await _os.deleteFile(tempFile);
        } on FileSystemException {
          return;
        }
        try {
          await _os.deleteFolder(tempDir, recursive: false);
        } on FileSystemException {
          // Non-empty or held — the OS temp reaper owns it now.
        }
      },
    );
  }

  // ── Database files ──
  //
  // On a filesystem a database file is simply a file at the key's path, so
  // every object operation already covers it: `list` sees it (and the
  // companion files an engine keeps beside it — a journal, a lock file —
  // as sibling keys), `deletePrefix(key)` with no trailing slash removes
  // the file and its companions by the raw-prefix rule, and a stream copy
  // is a valid copy of its bytes. Nothing here tracks which keys are
  // database files, and nothing has to.

  @override
  Future<DatabaseFile> databaseFile(String key) async {
    checkNotDisposed();
    await _ensureBackupAttribute();
    final file = _file(key);
    // The engine writes the file itself; the folders that hold it are
    // flushed here, since nothing later knows they were just created.
    await _flushCreated(await _os.createFolder(_parentOf(file)));
    return DatabaseFilePath(key: key, path: file);
  }

  @override
  Future<bool> isDatabaseFile(String key) async {
    checkNotDisposed();
    return false;
  }

  @override
  Future<void> copyDatabaseFile(
    String sourceKey,
    DatabaseFileHost dest,
    String destKey,
  ) async {
    checkNotDisposed();
    final source = _file(sourceKey);
    if (!await _os.fileExists(source)) throw FileNotFoundError(sourceKey);
    final target = await dest.databaseFile(destKey);
    if (target is! DatabaseFilePath) {
      throw ArgumentError.value(
        dest,
        'dest',
        'a filesystem database file can only be copied to a host that '
            'answers a filesystem path',
      );
    }
    await _replaceBody(target.path, (temp) => _os.copyFile(source, temp));
  }

  // ── Lifecycle ──

  @override
  Future<void> dispose() async {
    // The filesystem needs no releasing — dispose just arms the guard so
    // use-after-dispose fails fast instead of racing a torn-down owner.
    markDisposed();
  }
}
