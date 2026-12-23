/// Runs ops on a [CompatStore] and holds every answer to the model, op by op.
library;

import 'dart:typed_data';

import 'compat_store.dart';
import 'dump.dart';
import 'model.dart';
import 'ops.dart';
import 'text.dart';

/// Where a store and the model first differ: an op whose answer differs, or,
/// when every op agreed, the final dumps. [index] is the op's position, or the
/// number of ops for the final dumps.
final class Divergence {
  const Divergence({
    required this.index,
    required this.description,
    required this.expected,
    required this.actual,
    this.actualDetail,
  });

  /// The position of the op, or the number of ops for the final dumps.
  final int index;

  /// The op as text, or `final dump` for the final dumps.
  final String description;

  /// The model's answer.
  final String expected;

  /// The store's answer.
  final String actual;

  /// What the store's error carries in full, when its answer was an error.
  final String? actualDetail;

  @override
  String toString() =>
      'divergence at op $index ($description)\n  expected: $expected\n  actual:   $actual'
      '${actualDetail == null ? '' : '\n  store:    $actualDetail'}';
}

/// The answer of one op on [store]: the same text the model gives, and for a
/// read the bytes. A store that throws answers `error <runtime type>`, so an
/// error the contract names and an error it does not both show as a text.
Future<Answer> runOne(CompatStore store, Op op) async {
  try {
    switch (op) {
      case WriteOp(
        :final key,
        :final size,
        :final salt,
        :final contentType,
        :final metadata,
      ):
        await store.write(
          key,
          bodyOf(size, salt),
          contentType: contentType,
          metadata: metadata,
        );
        return const Answer('ok');
      case WriteStreamOp(
        :final key,
        :final size,
        :final salt,
        :final chunk,
        :final contentType,
        :final metadata,
      ):
        await store.writeStream(
          key,
          _chunks(bodyOf(size, salt), chunk),
          contentType: contentType,
          metadata: metadata,
        );
        return const Answer('ok');
      case ReadOp(:final key):
        final bytes = await store.read(key);
        if (bytes == null) return const Answer('error ObjectNotFoundError');
        return Answer(bytesText(bytes), bytes);
      case HeadOp(:final key):
        final facts = await store.head(key);
        if (facts == null) return const Answer('absent');
        return Answer(
          'info ${infoText(size: facts.size, contentType: facts.contentType, metadata: facts.metadata)}',
        );
      case DeleteOp(:final key):
        await store.delete(key);
        return const Answer('ok');
      case CopyOp(:final from, :final to):
        await store.copy(from, to);
        return const Answer('ok');
      case MoveOp(:final from, :final to):
        await store.move(from, to);
        return const Answer('ok');
      case ReplaceMetadataOp(:final key, :final contentType, :final metadata):
        await store.replaceMetadata(
          key,
          contentType: contentType,
          metadata: metadata,
        );
        return const Answer('ok');
      case ListKeysOp(:final prefix):
        final listed = await store.listKeys(prefix);
        return Answer('keys ${listed.join(',')}');
    }
  } catch (error) {
    // An error the adapter does not name carries its text in its answer, so a
    // model mismatch shows the failure itself.
    final text = '$error';
    if (text.startsWith('UnknownReleaseFailure:')) return Answer('error $text');
    return Answer.thrown('error ${error.runtimeType}', text);
  }
}

/// The bytes of [body] cut into chunks of [size], in order.
Iterable<Uint8List> _chunks(Uint8List body, int size) sync* {
  for (var at = 0; at < body.length; at += size) {
    final end = at + size > body.length ? body.length : at + size;
    yield body.sublist(at, end);
  }
}

/// The answers of [ops] run in order on [store], one per op.
Future<List<Answer>> runOps(CompatStore store, List<Op> ops) async {
  final answers = <Answer>[];
  for (final op in ops) {
    answers.add(await runOne(store, op));
  }
  return answers;
}

/// Runs [ops] on [store] and on a fresh model, in step, and returns the first
/// divergence: an op whose answer differs, bytes of a read included, or the
/// final dumps when every answer agreed. Null when the store and the model
/// agree throughout.
Future<Divergence?> compareToModel(CompatStore store, List<Op> ops) async {
  final model = ModelStore();
  for (var index = 0; index < ops.length; index++) {
    final op = ops[index];
    final expected = model.apply(op);
    final actual = await runOne(store, op);
    if (!expected.matches(actual)) {
      return Divergence(
        index: index,
        description: op.describe(),
        expected: expected.text,
        actual: actual.text,
        actualDetail: actual.detail,
      );
    }
  }
  final expectedDump = StoreDump.ofModel(model);
  final actualDump = await StoreDump.of(store);
  if (expectedDump != actualDump) {
    return Divergence(
      index: ops.length,
      description: 'final dump',
      expected: expectedDump,
      actual: actualDump,
    );
  }
  return null;
}
