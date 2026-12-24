import 'dart:async';

import 'package:cellar/src/testing/kit/report.dart';

/// A condition on a value, with the meaning of the matcher of the same name in
/// `package:matcher`.
abstract class Matcher {
  /// Creates a matcher.
  const Matcher();

  /// Null when [item] matches, else what is wrong with it.
  String? check(Object? item);

  /// What the matcher expects, as a phrase.
  String describe();
}

/// A matcher that waits for a future or runs a closure.
///
/// `Suite.expect` and [expectLater] accept one; [expect] refuses it, since a
/// check that does not wait would pass before the matcher had looked.
abstract class AsyncMatcher extends Matcher {
  /// Creates an async matcher.
  const AsyncMatcher();

  /// Null, or a [String] naming the mismatch, or a future of either.
  FutureOr<String?> checkAsync(Object? item);

  @override
  String? check(Object? item) => throw StateError(
    'An asynchronous matcher (${describe()}) needs expectLater or the '
    'expect of a running check.',
  );
}

/// The matcher for [value]: [value] itself when it is one, else `equals`.
Matcher wrap(Object? value) => value is Matcher ? value : equals(value);

/// Throws a [ConformanceFailure] with [message].
Never fail(String message) => throw ConformanceFailure(message);

/// Throws a [ConformanceFailure] unless [actual] matches [matcher].
///
/// [matcher] may be a value, which means `equals(value)`. An asynchronous
/// matcher is refused: use [expectLater], or the `expect` of a running check.
void expect(Object? actual, Object? matcher, {String? reason}) {
  final wrapped = wrap(matcher);
  final mismatch = wrapped.check(actual);
  if (mismatch != null) fail(failureMessage(actual, wrapped, mismatch, reason));
}

/// Completes when [actual] matches [matcher], and throws a
/// [ConformanceFailure] when it does not. Unlike [expect], it accepts an
/// asynchronous matcher and waits for it.
Future<void> expectLater(
  Object? actual,
  Object? matcher, {
  String? reason,
}) async {
  final wrapped = wrap(matcher);
  final mismatch = wrapped is AsyncMatcher
      ? await wrapped.checkAsync(actual)
      : wrapped.check(actual);
  if (mismatch != null) fail(failureMessage(actual, wrapped, mismatch, reason));
}

/// The message of a failed expectation.
String failureMessage(
  Object? actual,
  Matcher matcher,
  String mismatch,
  String? reason,
) {
  final buffer = StringBuffer()
    ..writeln('Expected: ${matcher.describe()}')
    ..writeln('  Actual: ${show(actual)}');
  if (mismatch.isNotEmpty) buffer.writeln('   Which: $mismatch');
  if (reason != null) buffer.writeln(reason);
  return buffer.toString().trimRight();
}

/// [value] as a short text.
String show(Object? value) {
  final String text;
  if (value is String) {
    text = "'${value.replaceAll("'", r"\'")}'";
  } else if (value is Function) {
    text = '<Closure>';
  } else {
    text = '$value';
  }
  return text.length <= 160 ? text : '${text.substring(0, 157)}...';
}

// ── Equality ────────────────────────────────────────────────────────────────

/// Matches a value equal to [expected]: `==`, or deeply for lists, sets and
/// maps, element by element. A [Matcher] among the elements applies as it
/// would on its own.
Matcher equals(Object? expected) => _Equals(expected);

class _Equals extends Matcher {
  const _Equals(this.expected);

  final Object? expected;

  static const _depthLimit = 100;

  @override
  String? check(Object? item) => _diff(expected, item, '', 0);

  @override
  String describe() => show(expected);

  String? _diff(Object? want, Object? have, String at, int depth) {
    if (want is Matcher) {
      final mismatch = want.check(have);
      if (mismatch == null) return null;
      final where = at.isEmpty ? '' : 'at location $at is ${show(have)} ';
      return mismatch.isEmpty
          ? '${where}does not match ${want.describe()}'
          : '$where$mismatch';
    }
    if (want == have ||
        (want is num && want.isNaN && have is num && have.isNaN)) {
      return null;
    }
    final where = at.isEmpty ? '' : 'at location $at is ';
    if (want is String) {
      return have is String
          ? '${where}different from ${show(want)}'
          : '$where${show(have)} instead of ${show(want)}';
    }
    if (depth > _depthLimit) return '${where}recursion depth limit exceeded';
    if (want is Set) {
      if (have is! Iterable) return '$where${show(have)} which is not Iterable';
      final other = have.toSet();
      for (final element in want) {
        if (other.every(
          (candidate) => _diff(element, candidate, at, depth + 1) != null,
        )) {
          return '${where}missing ${show(element)}';
        }
      }
      if (other.length != want.length) {
        return '$where${other.length > want.length ? 'larger' : 'smaller'} '
            'than expected';
      }
      return null;
    }
    if (want is Iterable) {
      if (have is! Iterable) return '$where${show(have)} which is not Iterable';
      final wanted = want.iterator;
      final had = have.iterator;
      for (var index = 0; ; index++) {
        final more = wanted.moveNext();
        final hasMore = had.moveNext();
        if (!more && !hasMore) return null;
        if (!more) return '$at[$index] is longer than expected';
        if (!hasMore) return '$at[$index] is shorter than expected';
        final nested = _diff(
          wanted.current,
          had.current,
          '$at[$index]',
          depth + 1,
        );
        if (nested != null) return nested;
      }
    }
    if (want is Map) {
      if (have is! Map) return '$where${show(have)} which is not a Map';
      final size = want.length == have.length
          ? ''
          : 'has different length and ';
      for (final key in want.keys) {
        if (!have.containsKey(key)) {
          return '$where$size is missing map key ${show(key)}';
        }
      }
      for (final key in have.keys) {
        if (!want.containsKey(key)) {
          return '$where$size has extra map key ${show(key)}';
        }
      }
      for (final key in want.keys) {
        final nested = _diff(want[key], have[key], "$at['$key']", depth + 1);
        if (nested != null) return nested;
      }
      return null;
    }
    return '$where${show(have)} instead of ${show(want)}';
  }
}

// ── Simple matchers ─────────────────────────────────────────────────────────

class _Predicate extends Matcher {
  const _Predicate(this._phrase, this._test);

  final String _phrase;
  final bool Function(Object? item) _test;

  @override
  String? check(Object? item) => _test(item) ? null : '';

  @override
  String describe() => _phrase;
}

/// Matches `null`.
const Matcher isNull = _Predicate('null', _isNull);

/// Matches anything but `null`.
const Matcher isNotNull = _Predicate('not null', _isNotNull);

/// Matches `true`.
const Matcher isTrue = _Predicate('true', _isTrue);

/// Matches `false`.
const Matcher isFalse = _Predicate('false', _isFalse);

/// Matches any value.
const Matcher anything = _Predicate('anything', _always);

bool _isNull(Object? item) => item == null;
bool _isNotNull(Object? item) => item != null;
bool _isTrue(Object? item) => item == true;
bool _isFalse(Object? item) => item == false;
bool _always(Object? item) => true;

/// Matches the very instance [expected], by `identical`.
Matcher same(Object? expected) => _Predicate(
  'same instance as ${show(expected)}',
  (item) => identical(item, expected),
);

/// Matches a string, collection or map with no element.
const Matcher isEmpty = _Emptiness('empty', true);

/// Matches a string, collection or map with at least one element.
const Matcher isNotEmpty = _Emptiness('non-empty', false);

class _Emptiness extends Matcher {
  const _Emptiness(this._phrase, this._empty);

  final String _phrase;
  final bool _empty;

  @override
  String? check(Object? item) {
    final bool? isEmpty = switch (item) {
      final String text => text.isEmpty,
      final Iterable<Object?> elements => elements.isEmpty,
      final Map<Object?, Object?> entries => entries.isEmpty,
      _ => null,
    };
    if (isEmpty == null) return 'is not a string, collection or map';
    return isEmpty == _empty ? null : '';
  }

  @override
  String describe() => _phrase;
}

/// Matches a value whose `length` matches [matcher].
Matcher hasLength(Object? matcher) => _HasLength(wrap(matcher));

class _HasLength extends Matcher {
  const _HasLength(this._length);

  final Matcher _length;

  @override
  String? check(Object? item) {
    final int length;
    try {
      length = (item as dynamic).length as int;
    } on Object {
      return 'has no length property';
    }
    return _length.check(length) == null ? null : 'has length of $length';
  }

  @override
  String describe() => 'an object with length of ${_length.describe()}';
}

/// Matches a string that ends with [suffix].
Matcher endsWith(String suffix) => _Predicate(
  'ends with ${show(suffix)}',
  (item) => item is String && item.endsWith(suffix),
);

/// Matches a string with [expected] in it, an iterable with it as an element
/// (or with an element that matches it), or a map with it as a key.
Matcher contains(Object? expected) => _Contains(expected);

class _Contains extends Matcher {
  const _Contains(this._expected);

  final Object? _expected;

  @override
  String? check(Object? item) {
    final expected = _expected;
    final found = switch (item) {
      final String text => expected is Pattern && text.contains(expected),
      final Iterable<Object?> elements =>
        expected is Matcher
            ? elements.any((element) => expected.check(element) == null)
            : elements.contains(expected),
      final Map<Object?, Object?> entries => entries.containsKey(expected),
      _ => null,
    };
    if (found == null) return 'is not a string, map or iterable';
    return found ? null : 'does not contain ${show(expected)}';
  }

  @override
  String describe() => 'contains ${show(_expected)}';
}

// ── Order ───────────────────────────────────────────────────────────────────

/// Matches a number below [limit].
Matcher lessThan(num limit) =>
    _Compared('a value less than', limit, (a) => a < limit);

/// Matches a number at most [limit].
Matcher lessThanOrEqualTo(num limit) =>
    _Compared('a value less than or equal to', limit, (a) => a <= limit);

/// Matches a number at least [limit].
Matcher greaterThanOrEqualTo(num limit) =>
    _Compared('a value greater than or equal to', limit, (a) => a >= limit);

class _Compared extends Matcher {
  const _Compared(this._phrase, this._limit, this._test);

  final String _phrase;
  final num _limit;
  final bool Function(num item) _test;

  @override
  String? check(Object? item) {
    if (item is! num) return 'is not a number';
    return _test(item) ? null : '';
  }

  @override
  String describe() => '$_phrase ${show(_limit)}';
}

// ── Collections ─────────────────────────────────────────────────────────────

/// Matches an iterable with exactly the elements of [expected], in any order.
/// Each expected element may be a matcher.
Matcher unorderedEquals(Iterable<Object?> expected) =>
    _Pairing('equals (in any order)', expected, allowExtra: false);

/// Matches an iterable that has an element for each of [expected], and may
/// have others. Each expected element may be a matcher.
Matcher containsAll(Iterable<Object?> expected) =>
    _Pairing('contains all of', expected, allowExtra: true);

class _Pairing extends Matcher {
  _Pairing(this._phrase, Iterable<Object?> expected, {required this.allowExtra})
    : _expected = expected.toList(),
      _matchers = [for (final element in expected) wrap(element)];

  final String _phrase;
  final List<Object?> _expected;
  final List<Matcher> _matchers;
  final bool allowExtra;

  @override
  String? check(Object? item) {
    if (item is! Iterable<Object?>) return 'is not Iterable';
    final actual = item.toList();
    if (!allowExtra && actual.length != _matchers.length) {
      return 'has length ${actual.length} instead of ${_matchers.length}';
    }
    // Each expected element takes one distinct actual element; an element
    // already taken is given up when another can serve.
    final taken = List<int>.filled(actual.length, -1);
    bool place(int wanted, Set<int> tried) {
      for (var at = 0; at < actual.length; at++) {
        if (_matchers[wanted].check(actual[at]) != null) continue;
        if (!tried.add(at)) continue;
        if (taken[at] < 0 || place(taken[at], tried)) {
          taken[at] = wanted;
          return true;
        }
      }
      return false;
    }

    for (var wanted = 0; wanted < _matchers.length; wanted++) {
      if (!place(wanted, {})) {
        return 'has no match for ${_matchers[wanted].describe()} at index '
            '$wanted';
      }
    }
    return null;
  }

  @override
  String describe() => '$_phrase ${show(_expected)}';
}

// ── Combinators ─────────────────────────────────────────────────────────────

/// Matches a value that [matcher] does not.
Matcher isNot(Object? matcher) => _IsNot(wrap(matcher));

class _IsNot extends Matcher {
  const _IsNot(this._inner);

  final Matcher _inner;

  @override
  String? check(Object? item) => _inner.check(item) == null ? '' : null;

  @override
  String describe() => 'not ${_inner.describe()}';
}

/// Matches a value that any of [matchers] matches.
Matcher anyOf(Iterable<Object?> matchers) =>
    _AnyOf([for (final matcher in matchers) wrap(matcher)]);

class _AnyOf extends Matcher {
  const _AnyOf(this._inner);

  final List<Matcher> _inner;

  @override
  String? check(Object? item) =>
      _inner.any((matcher) => matcher.check(item) == null) ? null : '';

  @override
  String describe() => _inner.map((matcher) => matcher.describe()).join(' or ');
}

/// Matches a value of type [T].
TypeMatcher<T> isA<T>() => TypeMatcher<T>._(const []);

/// Matches a value of type [T] whose features match.
final class TypeMatcher<T> extends Matcher {
  const TypeMatcher._(this._features);

  final List<(Object? Function(T item), String, Matcher)> _features;

  /// Also requires that [feature] of the value matches [matcher], which
  /// [description] names.
  TypeMatcher<T> having(
    Object? Function(T item) feature,
    String description,
    Object? matcher,
  ) => TypeMatcher<T>._([..._features, (feature, description, wrap(matcher))]);

  @override
  String? check(Object? item) {
    if (item is! T) return 'is not an instance of $T';
    for (final (feature, name, matcher) in _features) {
      final Object? value;
      try {
        value = feature(item);
      } on Object catch (error) {
        return 'threw ${show(error)} while reading $name';
      }
      if (matcher.check(value) != null) {
        return 'has $name with value ${show(value)}';
      }
    }
    return null;
  }

  @override
  String describe() => [
    'an instance of $T',
    for (final (_, name, matcher) in _features)
      'with $name that ${matcher.describe()}',
  ].join(' ');
}

// ── Errors and futures ──────────────────────────────────────────────────────

/// Matches a closure that throws, or a future that fails, with an error that
/// [matcher] matches. A closure is called at once; when it returns a future,
/// that future is the one that must fail.
AsyncMatcher throwsA(Object? matcher) => _Throws(wrap(matcher));

/// Matches a closure or future that throws a [StateError].
final AsyncMatcher throwsStateError = throwsA(isA<StateError>());

/// Matches a closure or future that throws an [ArgumentError].
final AsyncMatcher throwsArgumentError = throwsA(isA<ArgumentError>());

class _Throws extends AsyncMatcher {
  const _Throws(this._inner);

  final Matcher _inner;

  @override
  FutureOr<String?> checkAsync(Object? item) {
    if (item is Future<Object?>) return _fromFuture(item, 'emitted ');
    if (item is! Function) return 'was not a Function or Future';
    try {
      final value = (item as dynamic)();
      if (value is Future<Object?>) {
        return _fromFuture(value, 'returned a Future that emitted ');
      }
      return 'returned ${show(value)}';
    } on Object catch (error) {
      return _mismatch(error);
    }
  }

  Future<String?> _fromFuture(Future<Object?> future, String prefix) async {
    try {
      return '$prefix${show(await future)}';
    } on Object catch (error) {
      return _mismatch(error);
    }
  }

  String? _mismatch(Object error) {
    final mismatch = _inner.check(error);
    if (mismatch == null) return null;
    return 'threw ${show(error)}${mismatch.isEmpty ? '' : ' which $mismatch'}';
  }

  @override
  String describe() => 'throws ${_inner.describe()}';
}

/// Matches a future that completes with a value, rather than an error.
const AsyncMatcher completes = _Completes();

class _Completes extends AsyncMatcher {
  const _Completes();

  @override
  FutureOr<String?> checkAsync(Object? item) {
    if (item is! Future<Object?>) return 'was not a Future';
    return item.then((_) => null);
  }

  @override
  String describe() => 'completes successfully';
}
