import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/backend.dart';

import 'package:cellar/src/testing/kit/expect.dart';
import 'package:cellar/src/testing/kit/list_all.dart';
import 'package:cellar/src/testing/kit/suite.dart';
import 'package:cellar/src/testing/storage_backend/fixture_bytes.dart';

/// A handle the backend hands out, for a backend that can hand one out.
void materializeLaw(Suite s, StorageBackend Function() backend) {
  final expect = s.expect;
  s.group('materialize', () {
    s.check('a missing key throws ObjectNotFoundError', () async {
      final handles = backend().capabilities.materializer;
      if (handles == null) {
        s.notApplicable('this backend hands out no handle');
      }
      await backend().write('present', bytes('x'));
      final handle = await handles.materialize('present');
      await handle.dispose();
      expect(handles.materialize('nope'), throwsA(isA<ObjectNotFoundError>()));
    });
    s.check('materializeStream hands out a handle that no object operation '
        'sees, and stores nothing under its key', () async {
      final handles = backend().capabilities.materializer;
      if (handles == null) {
        s.notApplicable('this backend hands out no handle');
      }
      final handle = await handles.materializeStream(
        Stream.value(bytes('made')),
        key: 'made',
      );
      expect(handle.key, 'made');
      expect(await backend().exists('made'), isFalse);
      expect(
        (await listAll(backend(), '')).map((o) => o.key),
        isNot(contains('made')),
      );
      await handle.dispose();
      expect(await backend().exists('made'), isFalse);
    });
    s.check('materializeStream takes a stream of a narrower type, a '
        'Stream<Uint8List>', () async {
      final handles = backend().capabilities.materializer;
      if (handles == null) {
        s.notApplicable('this backend hands out no handle');
      }
      final handle = await handles.materializeStream(
        Stream<Uint8List>.value(bytes('made')),
        key: 'made',
      );
      await handle.dispose();
    });
  });
}
