/// Holds the name door's rule with a spec built here: an allowed name, a foreign
/// name, a reserved name no rule lists, and a name two rules match.
library;

import 'package:cellar/src/format/name_check.dart';
import 'package:cellar/src/format/record_check.dart' show FormatSpecViolation;
import 'package:cellar/src/format/spec_types.dart';
import 'package:test/test.dart';

const StoreSpec _spec = StoreSpec(
  owner: 'door_test',
  major: 1,
  minor: 0,
  names: [
    NameRule('ok', pattern: r'^ok$', nameClass: NameClass.owned),
    NameRule('folder', pattern: r'^a/.+$', nameClass: NameClass.owned),
    NameRule('twin', pattern: r'^a/.+$', nameClass: NameClass.owned),
  ],
);

void registerNameCheckTests() {
  group('the name door', () {
    test('an allowed name matches one rule and passes the check', () {
      expect(ruleFor(_spec, 'ok')?.id, 'ok');
      expect(
        () => checkChangingName(_spec, 'ok', call: 'writeFile'),
        returnsNormally,
      );
    });

    test('a foreign name matches no rule and is refused for a change', () {
      expect(ruleFor(_spec, 'stranger'), isNull);
      expect(
        () => checkChangingName(_spec, 'stranger', call: 'writeFile'),
        throwsA(
          isA<FormatSpecViolation>().having(
            (e) => e.problems.join(),
            'problems',
            contains('writeFile changes stranger'),
          ),
        ),
      );
    });

    test('a reserved name no rule lists is refused for a change', () {
      expect(ruleFor(_spec, '.cellar/stray'), isNull);
      expect(
        () => checkChangingName(_spec, '.cellar/stray', call: 'deleteFile'),
        throwsA(isA<FormatSpecViolation>()),
      );
    });

    test('a name two rules match is a spec bug, refused by ruleFor', () {
      expect(
        () => ruleFor(_spec, 'a/x'),
        throwsA(
          isA<FormatSpecViolation>().having(
            (e) => e.problems.join(),
            'problems',
            contains('a/x matches 2 rules: folder, twin'),
          ),
        ),
      );
    });
  });
}
