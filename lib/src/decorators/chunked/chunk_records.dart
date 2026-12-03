/// One chunk record of an object, as named by its backing-record key.
typedef ChunkRecord = ({String recordKey, int generation, int index});

// At most 15 digits: every such number is an exact integer on the web too,
// where an `int` is a double and a longer one would parse to a rounded value.
final _chunkTail = RegExp(r'^(0|[1-9][0-9]{0,14})__c(0|[1-9][0-9]{0,14})$');

/// The chunk records that belong to [key] among [recordKeys]: those that are
/// exactly `<key>__g<digits>__c<digits>`, with the generation and index parsed.
///
/// This is the only way the chunked layer decides that a record is an
/// object's. A record key built from a string prefix (`<key>__g`) also
/// matches the records of every other object whose key begins `<key>__g`
/// (`a__gallery` for `a`), so the layer deletes exact record keys that
/// this function returned and never a prefix.
List<ChunkRecord> chunkRecordsOf(String key, Iterable<String> recordKeys) {
  final head = '${key}__g';
  final records = <ChunkRecord>[];
  for (final recordKey in recordKeys) {
    if (!recordKey.startsWith(head)) continue;
    final match = _chunkTail.firstMatch(recordKey.substring(head.length));
    if (match == null) continue;
    final generation = int.tryParse(match.group(1)!);
    final index = int.tryParse(match.group(2)!);
    if (generation == null || index == null) continue;
    records.add((recordKey: recordKey, generation: generation, index: index));
  }
  return records;
}
