// vm-only: reads lib with dart:io.
@TestOn('vm')
library;

import 'package:test/test.dart';

import 'layout_rules.dart';

void main() {
  group('the layer law on encryption/', () {
    const cipher = 'lib/src/encryption/seal_cipher.dart';
    const cipherUri = 'package:cellar/src/encryption/seal_cipher.dart';

    test('refuses what the folder may not import', () {
      for (final uri in [
        'package:cellar/src/rules/reserved_metadata.dart',
        'package:cellar/src/format/spec_types.dart',
        'package:cellar/src/backends/part_store/part_store_backend.dart',
        'package:cellar/src/decorators/encrypted/encrypted_backend.dart',
        'package:cellar/src/cellar/cellar.dart',
        'package:crypto/crypto.dart',
        'dart:io',
      ]) {
        expect(layerBreach(cipher, uri), isNotNull, reason: uri);
      }
      for (final uri in [
        'package:cellar/src/foundation/clock.dart',
        'package:cellar/src/contract/errors.dart',
        'package:cellar/src/encryption/wrapping_keys.dart',
        'package:meta/meta.dart',
        'dart:typed_data',
      ]) {
        expect(layerBreach(cipher, uri), isNull, reason: uri);
      }
    });

    test('refuses an importer that may not reach the folder', () {
      for (final path in [
        'lib/src/foundation/clock.dart',
        'lib/src/contract/errors.dart',
        'lib/src/format/spec_types.dart',
        'lib/src/rules/reserved_metadata.dart',
        'lib/src/backends/part_store/part_store_backend.dart',
      ]) {
        expect(layerBreach(path, cipherUri), isNotNull, reason: path);
      }
      for (final path in [
        'lib/src/decorators/encrypted/encrypted_backend.dart',
        'lib/src/cellar/cellar.dart',
        'lib/src/testing/kit/report.dart',
      ]) {
        expect(layerBreach(path, cipherUri), isNull, reason: path);
      }
    });
  });

  test('an ask for a turn is refused when the turn is not awaited', () {
    for (final good in [
      'if (LoopShare.due() case final turn?) await turn;',
      'if (LoopShare.dueAt(out.length) case final turn?) await turn;',
      'if (LoopShare.dueAt(at(i)) case final turn?) await turn;',
    ]) {
      expect(asksAwaitTheirTurn(good), isTrue, reason: good);
    }
    for (final bad in [
      'LoopShare.due();',
      'await LoopShare.due();',
      'unawaited(LoopShare.dueAt(i));',
      'if (LoopShare.due() case final turn?) unawaited(turn);',
      'final ask = LoopShare.due;',
      'LoopShare\n    .due();',
    ]) {
      expect(asksAwaitTheirTurn(bad), isFalse, reason: bad);
    }
  });

  group('a lock that may be let go early is refused:', () {
    const lock =
        'final class L implements StoreLock, Finalizable { L(this.s); }'
        ' final closer = NativeFinalizer(x);';

    test('a finalizer on anything but the lock that is returned', () {
      expect(
        lockBreaches(
          '$lock StoreLock take() { final lock = L(s); '
          'closer.attach(lock, s, detach: lock); return lock; }',
        ),
        isEmpty,
      );
      for (final bad in [
        // A token beside the lock.
        '''
final class T implements Finalizable {}
StoreLock take() { final token = T(); closer.attach(token, s); return L(s); }
''',
        // The lock is another object than the one attached.
        '''
StoreLock take() { final lock = L(s); closer.attach(lock, s); return L(s); }
''',
      ]) {
        expect(lockBreaches('$lock $bad'), hasLength(1), reason: bad);
      }
    });

    test('a finalizer on an open file that its locks do not hold', () {
      const file =
          'final class F implements Finalizable { F(this.s); }'
          ' final closer = NativeFinalizer(x);'
          ' F open() { final file = F(s); closer.attach(file, s); return file; }';
      expect(
        lockBreaches(
          '$file final class L implements StoreLock { L(this.f); final F f; }',
        ),
        isEmpty,
      );
      expect(
        lockBreaches(
          '$file final class L implements StoreLock { int fd = 0; }',
        ),
        hasLength(1),
      );
    });

    test('a field that holds a lock nothing releases', () {
      for (final good in [
        'class A { StoreLock? _l; void end() { _l?.release(); } }',
        '''
class A { StoreLock? _l; void end() { final lock = _l; lock.release(); } }
''',
      ]) {
        expect(lockBreaches(good), isEmpty, reason: good);
      }
      for (final bad in [
        'class A { StoreLock? _l; void end() { _l = null; } }',
        'class A { final List<StoreLock> all = []; }',
      ]) {
        expect(lockBreaches(bad), hasLength(1), reason: bad);
      }
    });

    test('a constant constructor of a finalizable class', () {
      expect(lockBreaches('class N implements StoreLock { N(); }'), isEmpty);
      expect(
        lockBreaches('class N implements StoreLock { const N(); }'),
        hasLength(1),
      );
    });
  });

  test('a number of the call limit is found in code, not in a comment', () {
    expect(limitNumbersIn('/// See [directLength].\nconst a = 1;'), isEmpty);
    expect(
      limitNumbersIn('final long = n > directLength; var a = longCallsAtOnce;'),
      ['directLength', 'longCallsAtOnce'],
    );
  });

  for (final run in runLayoutRules()) {
    test('${run.rule}: ${run.description} (checked ${run.checked} files)', () {
      expect(run.checked, isPositive, reason: 'the rule looks at no file');
      expect([
        for (final b in run.breaches)
          '${b.file}: ${b.what}${b.count > 1 ? ' (${b.count})' : ''}',
      ], isEmpty);
    });
  }
}
