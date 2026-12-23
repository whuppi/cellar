import 'package:cellar/backend.dart';

import 'package:cellar/src/testing/kit/expect.dart';
import 'package:cellar/src/testing/kit/list_all.dart';
import 'package:cellar/src/testing/kit/suite.dart';
import 'package:cellar/src/testing/storage_backend/fixture_bytes.dart';

/// Listing and deleting by a raw string prefix.
void prefixLaw(Suite s, StorageBackend Function() backend) {
  final expect = s.expect;
  // ── list + deletePrefix — RAW string-prefix contract (S3-style) ─────
  s.group('list and deletePrefix', () {
    s.check('list returns exactly the objects under a prefix', () async {
      await backend().write('d/1', bytes('1'));
      await backend().write('d/2', bytes('2'));
      await backend().write('other/3', bytes('3'));
      final keys = (await listAll(backend(), 'd/')).map((o) => o.key).toSet();
      expect(keys, {'d/1', 'd/2'});
    });

    s.check('deletePrefix removes the whole subtree, nothing else', () async {
      await backend().write('x/1', bytes('1'));
      await backend().write('x/y/2', bytes('2'));
      await backend().write('keep/3', bytes('3'));
      await backend().deletePrefix('x/');
      expect(await backend().exists('x/1'), isFalse);
      expect(await backend().exists('x/y/2'), isFalse);
      expect(await backend().exists('keep/3'), isTrue);
    });
  });

  s.group('raw string-prefix contract', () {
    // Prefixes are raw string prefixes on every backend, S3-style: a
    // bare prefix crosses segment boundaries; a '/'-terminated prefix
    // scopes to the pseudo-directory. Divergence here is exactly the
    // cross-backend drift the contract exists to prevent.
    s.setUp(() async {
      await backend().write('pre/x', bytes('1'));
      await backend().write('pre2', bytes('2')); // single-segment sibling
      await backend().write('pre_old/y', bytes('3')); // partial-segment dir
      await backend().write('other/z', bytes('4'));
    });

    s.check('bare prefix matches every raw-prefixed key', () async {
      final keys = (await listAll(backend(), 'pre')).map((o) => o.key).toSet();
      expect(keys, {'pre/x', 'pre2', 'pre_old/y'});
    });

    s.check('slash-terminated prefix scopes to the pseudo-directory', () async {
      final keys = (await listAll(backend(), 'pre/')).map((o) => o.key).toSet();
      expect(keys, {'pre/x'});
    });

    s.check('empty prefix lists everything', () async {
      final keys = (await listAll(backend(), '')).map((o) => o.key).toSet();
      expect(keys, {'pre/x', 'pre2', 'pre_old/y', 'other/z'});
    });

    s.check(
      'bare deletePrefix removes every raw match, nothing else',
      () async {
        await backend().deletePrefix('pre');
        expect(await backend().exists('pre/x'), isFalse);
        expect(await backend().exists('pre2'), isFalse);
        expect(await backend().exists('pre_old/y'), isFalse);
        expect(await backend().exists('other/z'), isTrue);
      },
    );

    s.check('slash-terminated deletePrefix removes only the subtree', () async {
      await backend().deletePrefix('pre/');
      expect(await backend().exists('pre/x'), isFalse);
      expect(await backend().exists('pre2'), isTrue);
      expect(await backend().exists('pre_old/y'), isTrue);
    });
  });
}
