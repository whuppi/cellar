// Stub for FileSystemBackend on platforms without dart:io (web).
// Conditional imports resolve to the real implementation on native.

import 'dart:typed_data';

import 'package:cellar/src/contract/backend_capabilities.dart';
import 'package:cellar/src/contract/capabilities/age_stamper.dart';
import 'package:cellar/src/contract/capabilities/cellar_names_stamper.dart';
import 'package:cellar/src/contract/capabilities/leftover_sweeper.dart';
import 'package:cellar/src/contract/capabilities/object_materializer.dart';
import 'package:cellar/src/contract/capabilities/object_mover.dart';
import 'package:cellar/src/contract/capabilities/object_verifier.dart';
import 'package:cellar/src/contract/capabilities/other_writers.dart';
import 'package:cellar/src/contract/capabilities/store_clearer.dart';
import 'package:cellar/src/contract/dispose_guard.dart';
import 'package:cellar/src/contract/durability.dart';
import 'package:cellar/src/contract/list_page.dart';
import 'package:cellar/src/contract/materialized_object.dart';
import 'package:cellar/src/contract/object_info.dart';
import 'package:cellar/src/contract/storage_backend.dart';
import 'package:cellar/src/contract/storage_notice.dart';
import 'package:cellar/src/contract/write_options.dart';
import 'package:cellar/src/rules/key_validation.dart' as keys;
import 'package:meta/meta.dart';

/// Web stub for the native-only filesystem backend — constructor throws.
///
/// Mirrors the io variant's public surface, with the same parameter forms, so
/// code compiled for both targets analyzes against one shape. The gap: the test
/// functions beside the native class, such as `fileSystemBackendWithSeams`,
/// have no stub here. Their types come through `dart:io`, which this file
/// cannot import; white-box tests of the native class import them directly.
final class FileSystemBackend
    with DisposeGuard
    implements
        StorageBackend,
        ObjectMaterializer,
        MetadataRewritingMover,
        OtherWriters,
        ObjectVerifier,
        LeftoverSweeper,
        AgeStamper,
        CellarNamesStamper,
        StoreClearer {
  /// Throws [UnsupportedError]: the filesystem requires `dart:io`.
  FileSystemBackend(
    String baseDir, {
    bool excludeFromBackup = false,
    Durability durability = Durability.relaxed,
    bool checksum = false,
    bool verifyReads = false,
    bool purgeable = false,
    void Function(StorageNotice notice)? onNotice,
  }) {
    throw UnsupportedError(
      'FileSystemBackend($baseDir, excludeFromBackup: $excludeFromBackup, durability: $durability, '
      'checksum: $checksum, verifyReads: $verifyReads, '
      'purgeable: $purgeable, '
      'onNotice: ${onNotice == null ? 'none' : 'set'}) requires dart:io and is '
      'not available on web.',
    );
  }

  /// Throws [UnsupportedError] — see the io variant.
  @override
  Future<int> commitToken() => throw UnsupportedError('stub');

  /// Throws [UnsupportedError] — see the io variant.
  @override
  Future<void> settle() => throw UnsupportedError('stub');

  /// Throws [UnsupportedError] — see the io variant.
  @override
  Future<VerifyOutcome> verify(String key) => throw UnsupportedError('stub');

  /// Throws [UnsupportedError] — see the io variant.
  @override
  Future<void> move(String sourceKey, String destKey) =>
      throw UnsupportedError('stub');

  /// Throws [UnsupportedError] — see the io variant.
  @override
  @internal
  Future<void> moveRewritingMetadata(
    String sourceKey,
    String destKey,
    Map<String, String> Function(Map<String, String> sourceMetadata) rewrite,
  ) => throw UnsupportedError('stub');

  /// Throws [UnsupportedError] — see the io variant.
  @override
  Future<void> stamp(
    String key, {
    required DateTime agedFrom,
    required String ifMatch,
  }) => throw UnsupportedError('stub');

  /// Throws [UnsupportedError] — see the io variant.
  @override
  @internal
  Future<void> stampCellarNames(
    String key,
    Map<String, String> Function(Map<String, String> metadata) rewrite, {
    String? ifMatch,
    bool durable = true,
  }) => throw UnsupportedError('stub');

  /// Mirrors the io variant's field — see it for semantics.
  late final Durability durability;

  /// Mirrors the io variant's field — see it for semantics.
  late final bool checksum;

  /// Mirrors the io variant's field — see it for semantics.
  late final bool verifyReads;

  /// Mirrors the io variant's constant — see it for semantics.
  static const String tombstoneSuffix = keys.tombstoneSuffix;

  /// Mirrors the io variant's constant — see it for semantics.
  static const String writeTempSuffix = keys.writeTempSuffix;

  @override
  String get disposeLabel => 'FileSystemBackend';

  /// Offers nothing: the stub throws on every call, so it must not claim a
  /// capability it cannot deliver.
  @override
  BackendCapabilities get capabilities => const BackendCapabilities.none();

  /// Throws [UnsupportedError] — see the io variant.
  @override
  Future<void> sweep({DateTime? deletionNow}) async {
    throw UnsupportedError('stub');
  }

  @override
  Future<void> write(
    String key,
    Uint8List bytes, [
    WriteOptions options = const WriteOptions(),
  ]) => throw UnsupportedError('stub');
  @override
  Future<void> writeStream(
    String key,
    Stream<List<int>> byteStream, [
    WriteOptions options = const WriteOptions(),
  ]) => throw UnsupportedError('stub');
  @override
  Stream<List<int>> readStream(String key) => throw UnsupportedError('stub');
  @override
  Future<Uint8List> read(String key) => throw UnsupportedError('stub');
  @override
  Future<Uint8List> readRange(
    String key, {
    required int start,
    required int length,
  }) => throw UnsupportedError('stub');
  @override
  Future<ObjectInfo?> head(String key) => throw UnsupportedError('stub');
  @override
  Future<bool> exists(String key) => throw UnsupportedError('stub');
  @override
  Future<void> delete(String key, {String? ifMatch}) =>
      throw UnsupportedError('stub');
  @override
  Future<void> deletePrefix(String prefix) => throw UnsupportedError('stub');
  @override
  Future<ListPage> listPage(
    String prefix, {
    String? cursor,
    required int limit,
    bool withInfo = false,
  }) => throw UnsupportedError('stub');
  @override
  Stream<ObjectEntry> walk(String prefix, {bool withInfo = false}) =>
      throw UnsupportedError('stub');
  @override
  Future<void> copy(String sourceKey, String destKey) =>
      throw UnsupportedError('stub');
  @override
  Future<void> replaceMetadata(
    String key, {
    String? contentType,
    Map<String, String> metadata = const {},
    String? ifMatch,
  }) => throw UnsupportedError('stub');
  @override
  Future<MaterializedFile> materialize(
    String key, {
    bool decrypt = true,
    bool privateCopy = false,
  }) => throw UnsupportedError('stub');
  @override
  Future<MaterializedFile> materializeStream(
    Stream<List<int>> stream, {
    required String key,
  }) => throw UnsupportedError('stub');
  @override
  Future<void> clear() => throw UnsupportedError('stub');

  @override
  Future<void> dispose() => throw UnsupportedError('stub');
}
