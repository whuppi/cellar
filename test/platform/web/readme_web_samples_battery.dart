/// The README's samples that need a browser, called as the page shows them.
/// Invoked ONLY by the web suite.
library;

import 'dart:js_interop';
import 'dart:typed_data';

import 'package:cellar/cellar.dart';
import 'package:test/test.dart';
import 'package:web/web.dart' as web;

import '../../../tool/compat/web/idb_io.dart' show deleteDatabases;
import '../../doc_samples/web/materialize.dart';
import '../../doc_samples/web/old_tab.dart' as old_tab;
import '../../harness/timeouts.dart';
import 'old_tab_stand_in.dart';

final class _NoPlayer implements NativePlayer {
  @override
  void open(String path) => fail('a browser gives no path: $path');
}

/// Runs the samples of `test/doc_samples/web/`.
void runReadmeWebSamplesBattery() {
  group('README, in a browser', () {
    test('a video element gets a URL, which ends with the handle', () async {
      const name = 'cellar_readme_materialize';
      addTearDown(() => deleteDatabases(['${name}__default']));
      final cellar = Cellar(name: name);
      addTearDown(cellar.dispose);
      await cellar.open();
      await cellar.write('episodes/planet-earth/s01e03', Uint8List(10));

      final video = web.HTMLVideoElement();
      await materialize(cellar, _NoPlayer(), video);
      expect(video.src, startsWith('blob:'));
      await expectLater(
        web.window.fetch(video.src.toJS).toDart,
        throwsA(anything),
      );
    });

    // The sample keeps the default wait of ten seconds.
    test('the store opens once the older tab that holds it closes', () async {
      final tab = await OldTabStandIn.open('app__default');
      addTearDown(() => deleteDatabases(['app__default']));
      addTearDown(tab.terminate);
      addTearDown(old_tab.cellar.dispose);

      final opened = old_tab.openStore();
      await expectLater(old_tab.cellar.open(), throwsA(isA<StoreHeldError>()));
      await tab.close();
      await opened;
      expect(old_tab.cellar.storeAccess, StoreAccess.free);
      await old_tab.cellar.write('watchlist', Uint8List(3));
      expect(await old_tab.cellar.exists('watchlist'), isTrue);
    }, timeout: t(60));
  });
}
