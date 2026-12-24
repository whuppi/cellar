/// The vocabulary a format spec is written in.
///
/// A spec says everything one owner may write at one `major.minor`: the
/// names it creates, the fields of each record, and each byte layout. A spec
/// file holds `const` values of these types and nothing else, so the spec is
/// data the code holds, never code that decides.
///
/// A store's mark names its major and the highest minor any build wrote into
/// it. A build holds the specs of every format it reads. A spec file never
/// changes once a release tag holds it; a change takes a new minor (additive)
/// or a new major (breaking).
library;

/// The JSON types a field may hold.
enum JsonType {
  /// A whole number.
  integer,

  /// A string.
  string,

  /// A map from string keys.
  object,

  /// `null`.
  nullValue,

  /// `true` or `false`.
  boolean,
}

/// Whether a field must be present.
enum Presence {
  /// Every record holds it.
  required,

  /// A record may lack it; [FieldSpec.absentMeans] says what that means.
  optional,
}

/// How a field added in a minor survives an older build of the same major
/// that does not know it. Every field a minor adds declares one kind; the
/// fields of a major's `.0` spec are [base].
enum FieldKind {
  /// A field of the major's first spec.
  base,

  /// No other stored value determines it. An older build keeps it on an
  /// in-place change and drops it on a replace.
  independent,

  /// Derived from the body's bytes. It lives inside the map that describes
  /// the body, which every writer of a new body rebuilds without it.
  boundToBody,

  /// Derived from other fields of the same record. It lives in a group that
  /// names the record's `rev`; an older build's rewrite writes a new `rev`,
  /// so the group no longer matches and reads as absent.
  boundToRecord,

  /// Derived from the whole store (a total, an index). It names the store's
  /// commit counter; any commit by any build moves the counter, so a stale
  /// value reads as absent.
  boundToStore,

  /// A name beside an object, carrying the object's `rev`; after an older
  /// build replaces, moves or deletes the object it matches nothing and is
  /// swept.
  companion,
}

/// One field of a record.
final class FieldSpec {
  /// A field named [name].
  const FieldSpec(
    this.name, {
    required this.types,
    this.presence = Presence.required,
    this.absentMeans,
    this.pattern,
    this.volatile = false,
    this.kind = FieldKind.base,
    this.record,
  });

  /// The key in the JSON map. Never reused for another meaning.
  final String name;

  /// The JSON types the field may hold.
  final Set<JsonType> types;

  /// Whether a record must hold it.
  final Presence presence;

  /// What an absent field means; required when [presence] is optional.
  final String? absentMeans;

  /// A regular expression a string value matches in full, or null.
  final String? pattern;

  /// Whether the value is drawn at random or from a clock, so two writes of
  /// the same object differ in it.
  final bool volatile;

  /// How the field survives an older build of the same major.
  final FieldKind kind;

  /// The record a value of type [JsonType.object] holds, or null for a map
  /// of strings to strings.
  final RecordSpec? record;
}

/// One kind of JSON map or stored row.
final class RecordSpec {
  /// A record named [name].
  const RecordSpec(
    this.name, {
    required this.fields,
    this.markField,
    this.carriedLast = false,
  });

  /// What the record is, for messages: `sidecar`, `format mark`, `objects row`.
  final String name;

  /// Every field the record may hold.
  final List<FieldSpec> fields;

  /// The field whose presence tells cellar's record from a caller's file, or
  /// null when the record's place alone says it is cellar's.
  final String? markField;

  /// Whether fields this build does not list are written after the listed ones
  /// instead of before them; fixed for the life of the record.
  final bool carriedLast;
}

/// The class of a stored name, which says what cellar may do with it.
enum NameClass {
  /// A stored truth: created, rewritten and deleted by cellar; it conforms.
  owned,

  /// Left only by a crash; swept when provably cellar's.
  transient,

  /// A lock or owner file, or a folder cellar keeps for itself.
  reserved,

  /// Inside a volume: created, moved, copied and deleted whole; never read
  /// or written inside.
  volumeInterior,
}

/// One kind of name an owner creates in a store.
final class NameRule {
  /// A rule named [id].
  const NameRule(
    this.id, {
    required this.pattern,
    required this.nameClass,
    this.record,
    this.layout,
  });

  /// A stable id for messages and for codecs: `sidecar`, `formatMark`.
  final String id;

  /// A regular expression the stored name matches in full, relative to the
  /// store's root (a file path on a file system, an object store and key on
  /// IndexedDB, a record key in a part store).
  final String pattern;

  /// What cellar may do with a name of this rule.
  final NameClass nameClass;

  /// The record such a name holds, or null.
  final RecordSpec? record;

  /// The byte layout such a name holds, or null.
  final BinaryLayout? layout;
}

/// Byte order of a binary field.
enum ByteOrder {
  /// Least significant byte first.
  little,

  /// Most significant byte first.
  big,
}

/// One field of a byte layout.
final class BinaryField {
  /// A field of [width] bytes at [offset].
  const BinaryField(
    this.name, {
    required this.offset,
    required this.width,
    this.order = ByteOrder.little,
    this.constant,
  });

  /// What the field holds.
  final String name;

  /// Its first byte.
  final int offset;

  /// Its length in bytes.
  final int width;

  /// The order of its bytes, for a number.
  final ByteOrder order;

  /// The value it always holds, or null.
  final int? constant;
}

/// A byte layout.
final class BinaryLayout {
  /// A layout of [length] bytes.
  const BinaryLayout(this.name, {required this.length, required this.fields});

  /// What it is: `clock file`.
  final String name;

  /// Its total length in bytes, or null when it varies.
  final int? length;

  /// Its fields, in offset order.
  final List<BinaryField> fields;
}

/// Everything one owner may write at one `major.minor`.
final class StoreSpec {
  /// The spec of [owner] at [major].[minor].
  const StoreSpec({
    required this.owner,
    required this.major,
    required this.minor,
    required this.names,
    this.constants = const {},
    this.carries = const [],
    this.databaseVersion,
  });

  /// The owner's name, as in `tool/formats.yaml`.
  final String owner;

  /// Breaking changes raise it; a build refuses a major it does not hold.
  final int major;

  /// Additive changes raise it; a build of the same major reads and writes a
  /// store of any minor.
  final int minor;

  /// Every name the owner creates, each with what it holds.
  final List<NameRule> names;

  /// Numbers a body's split or a name depends on: `partSize`, `stripes`.
  final Map<String, int> constants;

  /// Names of older formats this one may still hold until they are drained.
  final List<NameRule> carries;

  /// The IndexedDB database version this format needs, or null.
  final int? databaseVersion;
}
