/// `deletePrefix` never leaves a body listed without the metadata it had.
///
/// Checked over every disk state a power cut can leave
/// (`forEveryCrashState`), with three objects that have metadata under the
/// prefix: each key is absent, or listed with the content type and metadata
/// it was written with. After the call returned every key under the prefix
/// is absent, and keys outside it are untouched.
library;

import 'dart:typed_data';

import 'package:cellar/src/contract/write_options.dart';
import 'package:cellar/src/testing/kit/list_all.dart';
import 'package:test/test.dart';

import '../../harness/kill_points.dart';

const _options = WriteOptions(contentType: 'image/png', metadata: {'a': 'b'});

Uint8List _bytes(String text) => Uint8List.fromList(text.codeUnits);

void registerFileSystemDeletePrefixTests() {
  const cases = <String, (String, List<String>)>{
    'a prefix that ends with a slash': ('dir/', ['dir/k1', 'dir/k2', 'dir/k3']),
    'a bare prefix that names the keys': (
      'dir/k',
      ['dir/k1', 'dir/k2', 'dir/k3'],
    ),
    'a bare prefix at the root': ('k', ['k1', 'k2', 'k3']),
    'the empty prefix': ('', ['k1', 'k2', 'k3', 'dir/k1', 'dir/k2']),
  };
  for (final MapEntry(key: name, value: (prefix, keys)) in cases.entries) {
    test(name, () async {
      await forEveryCrashState(
        arrange: (b) async {
          for (final key in keys) {
            await b.write(key, _bytes('body of $key'), _options);
          }
          await b.write('other/z', _bytes('kept'), _options);
        },
        // The call takes every stripe (`_underStripes` over all of them), and a
        // used store has every stripe lock file on disk, so the call creates
        // none: the lock files are durable before the crash states are taken.
        arrangeOnDisk: (disk) async {
          for (var stripe = 0; stripe <= 16; stripe++) {
            final lock = await disk.lockFile(
              '/store/.cellar/locks/${stripe.toRadixString(16)}',
            );
            await lock.release();
          }
        },
        act: (b) => b.deletePrefix(prefix),
        check: (fresh, returned) async {
          final listed = await fresh.list('');
          for (final key in keys) {
            final found = [
              for (final info in listed)
                if (info.key == key) info,
            ];
            if (found.isEmpty) continue;
            expect(returned, isFalse, reason: '$key is back after the call');
            expect(
              found.single.contentType,
              'image/png',
              reason: '$key is listed without the content type it had',
            );
            expect(found.single.metadata, {
              'a': 'b',
            }, reason: '$key is listed without the metadata it had');
          }
          if (prefix.isEmpty) return;
          final kept = (await fresh.head('other/z'))!;
          expect(kept.metadata, {'a': 'b'});
        },
      );
    });
  }
}
