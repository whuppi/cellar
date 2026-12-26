import 'dart:async';

import 'package:cellar/backend.dart';
import 'package:cellar/cellar.dart';
import 'package:cellar/src/testing/conditions/conditions_conformance.dart';
import 'package:cellar/src/testing/conditions/conditions_observed.dart';
import 'package:cellar/src/testing/kit/conformance_bucket.dart';
import 'package:cellar/src/testing/kit/expect.dart';
import 'package:cellar/src/testing/kit/suite.dart';

/// Through a Cellar, a failed condition announces nothing and a passed one
/// announces once.
void cellarConditionsLaw(Suite s, ConditionsStack Function() built) {
  final expect = s.expect;
  StorageBackend stack() => built().backend;
  s.group('Cellar', () {
    late Cellar cellar;
    late List<CellarChange> heard;
    late StreamSubscription<CellarChange> subscription;

    s.setUp(() async {
      cellar = Cellar.withBackends({
        conformanceBucket: stack(),
      }, defaultBucket: conformanceBucket);
      await cellar.open();
      heard = [];
      subscription = cellar.changes.listen(heard.add);
    });

    s.tearDown(() async {
      await subscription.cancel();
      await cellar.dispose();
    });

    s.check('announces nothing for a failed condition, one event for a passed '
        'one', () async {
      await cellar.write('a', conditionBytes('one'));
      expect(await announcedSoFar(cellar, heard), hasLength(1));

      await expectLater(
        cellar.write('a', conditionBytes('two'), ifAbsent: true),
        throwsA(isA<PreconditionFailedError>()),
      );
      await expectLater(
        cellar.delete('a', ifMatch: 'x-y'),
        throwsA(isA<PreconditionFailedError>()),
      );
      await expectLater(
        cellar.replaceMetadata('a', metadata: {'k': 'v'}, ifMatch: 'x-y'),
        throwsA(isA<PreconditionFailedError>()),
      );
      expect(await announcedSoFar(cellar, heard), isEmpty);

      final etag = (await cellar.head('a'))!.etag;
      await cellar.write('a', conditionBytes('two'), ifMatch: etag);
      expect(await announcedSoFar(cellar, heard), hasLength(1));
    });
  });
}
