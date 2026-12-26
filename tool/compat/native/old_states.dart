// vm-only: the states a 1.0.0 store can be left in that a seeded run of ops does
// not reach. The release's real code makes each one (runner/bin/states.dart.in),
// and `test/fixtures/old_states/v1_0_0.json` holds their files and what the
// release answered, so the suite opens them with no release at hand. The
// cross-version battery makes them again and compares.
library;

import 'dart:convert';
import 'dart:io';

import 'cross_version.dart';

/// The committed states of 1.0.0.
const String oldStatesPath = 'test/fixtures/old_states/v1_0_0.json';

/// One state: its files by their path under the bucket, as text, and what
/// the release answered for its keys.
typedef OldState = ({Map<String, String> files, Object? answers});

/// The states of the committed file, by name.
Map<String, OldState> readOldStates() => _decode(
  jsonDecode(File(oldStatesPath).readAsStringSync()) as Map<String, Object?>,
);

Map<String, OldState> _decode(Map<String, Object?> json) => {
  for (final MapEntry(:key, :value) in json.entries)
    if (value case {
      'files': final Map<String, Object?> files,
      'answers': final Object? answers,
    })
      key: (files: files.cast<String, String>(), answers: answers),
};

/// Writes the files of [state] under [folder].
void plantOldState(OldState state, String folder) {
  for (final MapEntry(key: path, value: text) in state.files.entries) {
    File('$folder/$path')
      ..parent.createSync(recursive: true)
      ..writeAsBytesSync(latin1.encode(text));
  }
}

/// Has the release [tag] make every state under [scratchFolder], and returns
/// them.
Future<Map<String, OldState>> makeOldStates(
  String tag,
  String scratchFolder,
) async {
  final answers = await runTagStates(tag: tag, folder: scratchFolder);
  return {
    for (final MapEntry(key: name, value: said) in answers.entries)
      name: (
        files: {
          for (final (path, bytes) in _filesOf('$scratchFolder/$name'))
            path: latin1.decode(bytes),
        },
        answers: said,
      ),
  };
}

List<(String, List<int>)> _filesOf(String folder) => [
  for (final entry in Directory(folder).listSync(recursive: true))
    if (entry is File)
      (
        entry.path.substring(folder.length + 1).replaceAll(r'\', '/'),
        entry.readAsBytesSync(),
      ),
]..sort((a, b) => a.$1.compareTo(b.$1));

/// The JSON of [states], which [readOldStates] reads.
String encodeOldStates(Map<String, OldState> states) =>
    '${const JsonEncoder.withIndent('  ').convert({
      for (final MapEntry(key: name, value: state) in states.entries) name: {'files': state.files, 'answers': state.answers},
    })}\n';

/// [encoded] with the clock readings of the release's own names taken out: the
/// 13 hex digits of a write temp and the digits of a decrypted one.
String withoutClock(String encoded) => encoded
    .replaceAll(RegExp(r'\.cellar_write\.[0-9a-f]{13}\b'), '.cellar_write.T')
    .replaceAll(RegExp(r'\.__decrypted\.\d+-'), '.__decrypted.T-');
