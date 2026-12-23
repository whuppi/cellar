/// Encodes and decodes a byte layout the spec names: the fields at their
/// offsets, in their byte order, with the constants the spec fixes. Only the
/// numbers of a layout pass through here; a caller's bytes never do.
library;

import 'dart:typed_data';

import 'package:cellar/src/format/record_check.dart' show FormatSpecViolation;
import 'package:cellar/src/format/spec_types.dart';

/// The bytes of [layout] with [values] in its fields. Every field of the layout
/// is given, except a field with a constant, which is written as the constant
/// and must not be given. Throws [FormatSpecViolation] for a name the layout
/// does not list, a missing field, a given constant, a value that does not fit
/// its width (or is negative), or a field that lies beyond the layout's length.
Uint8List encodeLayout(BinaryLayout layout, Map<String, int> values) {
  final problems = <String>[];
  final names = {for (final field in layout.fields) field.name};
  for (final name in values.keys) {
    if (!names.contains(name)) {
      problems.add('${layout.name}: field $name is not in the spec');
    }
  }
  final length = _lengthOf(layout);
  for (final field in layout.fields) {
    if (field.offset + field.width > length) {
      problems.add(
        '${layout.name}: field ${field.name} lies beyond the length',
      );
    }
    if (field.constant != null) {
      if (values.containsKey(field.name)) {
        problems.add('${layout.name}: constant field ${field.name} is given');
      }
      continue;
    }
    final value = values[field.name];
    if (value == null) {
      problems.add('${layout.name}: field ${field.name} is absent');
    } else if (!_fits(value, field.width)) {
      problems.add(
        '${layout.name}: field ${field.name} holds $value, which does not fit '
        '${field.width} bytes',
      );
    }
  }
  if (problems.isNotEmpty) {
    throw FormatSpecViolation(layout.name, problems);
  }
  final bytes = Uint8List(length);
  for (final field in layout.fields) {
    _write(bytes, field, field.constant ?? values[field.name]!);
  }
  return bytes;
}

/// The values of every field of [layout] in [bytes], by field name. The bytes
/// must hold the layout's length; a shorter answer is a caller's to check
/// first. The problems a read can show (a constant that reads otherwise) are
/// [layoutProblems]'s to report.
Map<String, int> decodeLayout(BinaryLayout layout, Uint8List bytes) {
  final length = _lengthOf(layout);
  if (bytes.length < length) {
    throw FormatSpecViolation(layout.name, [
      '${layout.name}: ${bytes.length} bytes, and the spec holds $length',
    ]);
  }
  return {for (final field in layout.fields) field.name: _read(bytes, field)};
}

/// What is wrong with [bytes] as [layout] reads them: too short, or a field
/// with a constant that reads otherwise. An empty list is a layout as cellar
/// writes it.
List<String> layoutProblems(BinaryLayout layout, Uint8List bytes) {
  final length = _lengthOf(layout);
  if (bytes.length < length) {
    return [
      '${layout.name}: ${bytes.length} bytes, and the spec holds $length',
    ];
  }
  return [
    for (final field in layout.fields)
      if (field.constant != null && _read(bytes, field) != field.constant)
        '${layout.name}: field ${field.name} reads ${_read(bytes, field)}, and the spec fixes ${field.constant}',
  ];
}

int _lengthOf(BinaryLayout layout) {
  final length = layout.length;
  if (length != null) return length;
  var end = 0;
  for (final field in layout.fields) {
    final fieldEnd = field.offset + field.width;
    if (fieldEnd > end) end = fieldEnd;
  }
  return end;
}

bool _fits(int value, int width) {
  if (value < 0) return false;
  if (width >= 8) return true;
  return value < (1 << (8 * width));
}

void _write(Uint8List bytes, BinaryField field, int value) {
  for (var i = 0; i < field.width; i++) {
    final shift = field.order == ByteOrder.little
        ? 8 * i
        : 8 * (field.width - 1 - i);
    bytes[field.offset + i] = (value >> shift) & 0xff;
  }
}

int _read(Uint8List bytes, BinaryField field) {
  var value = 0;
  for (var i = 0; i < field.width; i++) {
    final shift = field.order == ByteOrder.little
        ? 8 * i
        : 8 * (field.width - 1 - i);
    value |= bytes[field.offset + i] << shift;
  }
  return value;
}
