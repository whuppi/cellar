// vm-only: runs a release tag's code through run_tag.sh, under a timeout, and
// parses the JSON line it prints.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// One op's answer from a tag's build: its text, and the bytes of a read.
final class TagAnswer {
  const TagAnswer(this.text, this.bytes, this.defect);

  final String text;
  final Uint8List? bytes;

  /// The id of the known defect the op met, or null.
  final String? defect;
}

/// What a tag's build answered over a slice of a seed's ops, and the final dump.
final class TagRun {
  const TagRun({
    required this.seed,
    required this.first,
    required this.answers,
    required this.dump,
  });

  final int seed;
  final int first;
  final List<TagAnswer> answers;
  final String dump;
}

/// Runs `tool/compat/run_tag.sh` with [args] under [timeout] and returns the last
/// JSON line of its stdout. Throws [StateError] with the script's stderr when it
/// fails.
Future<String> _runTagJsonLine(
  List<String> args,
  Duration timeout, {
  Map<String, String> environment = const {},
}) async {
  final process = await Process.start(
    'bash',
    ['tool/compat/run_tag.sh', ...args],
    environment: {
      ...environment,
      'CELLAR_COMPAT_DART_BIN': File(Platform.resolvedExecutable).parent.path,
    },
  );
  final stdoutText = process.stdout.transform(utf8.decoder).join();
  final stderrText = process.stderr.transform(utf8.decoder).join();
  final code = await process.exitCode.timeout(
    timeout,
    onTimeout: () {
      process.kill();
      throw TimeoutException('run_tag.sh ${args[0]} passed $timeout', timeout);
    },
  );
  final out = await stdoutText;
  final err = await stderrText;
  if (code != 0) {
    throw StateError('run_tag.sh ${args[0]} exited $code: $err');
  }
  return out.split('\n').lastWhere((l) => l.startsWith('{'));
}

/// Runs ops [first, first + count) of [seed] on the store at [folder], through the
/// API [api] of release [tag], opened under [stack] (`plain`, `chunked` or
/// `encrypted`), and returns its answers and final dump.
Future<TagRun> runTagStore({
  required String tag,
  required int api,
  required String folder,
  required int seed,
  required int count,
  required int first,
  String stack = 'plain',
  Duration timeout = const Duration(minutes: 10),
  Map<String, String> environment = const {},
}) async {
  // run_tag.sh changes into its temp package, so the store path must be absolute.
  final absolute = Directory(folder).absolute.path;
  final line = await _runTagJsonLine(
    [tag, '$api', absolute, '$seed', '$count', '$first', stack],
    timeout,
    environment: environment,
  );
  final json = jsonDecode(line) as Map<String, Object?>;
  final answers = <TagAnswer>[];
  for (final item in json['answers']! as List<Object?>) {
    final answer = item! as Map<String, Object?>;
    final encoded = answer['bytes'];
    answers.add(
      TagAnswer(
        answer['text']! as String,
        encoded is String ? base64.decode(encoded) : null,
        answer['defect'] as String?,
      ),
    );
  }
  return TagRun(
    seed: json['seed']! as int,
    first: json['first']! as int,
    answers: answers,
    dump: json['dump']! as String,
  );
}

/// Runs the release's encryptor check (`run_tag.sh <tag> 1 . 1 0 0 encrypt-check`)
/// and returns the decoded JSON it prints: the hex of its bytes for each check
/// plaintext.
Future<Map<String, Object?>> runTagEncryptCheck({
  required String tag,
  Duration timeout = const Duration(minutes: 10),
}) async {
  final line = await _runTagJsonLine([
    tag,
    '1',
    '.',
    '1',
    '0',
    '0',
    'encrypt-check',
  ], timeout);
  return jsonDecode(line) as Map<String, Object?>;
}
