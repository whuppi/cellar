/// The plan of the committed compat fixtures: which runs exist, which mix each
/// seed draws by, and that every mix name the tag-side driver reads resolves. The
/// generator (`tool/compat/make_fixtures.dart`) runs this plan, so this guard
/// checks the plan without a release worktree or a run of any tag.
library;

import 'package:test/test.dart';

import '../../tool/compat/core/fixture_plan.dart';
import '../../tool/compat/core/fixture_stacks.dart';

void main() {
  test(
    'each stack of v1.0.0 has its seeds, and the plan lists each run once',
    () {
      final plan = fixturePlan();
      // Three default stacks of 16 seeds, and chunked64 and chunkedEncrypted of 8.
      final v1 = plan.where((job) => job.tag == 'v1.0.0').toList();
      expect(v1, hasLength(64));
      final runs = {
        for (final job in plan) '${job.tag}/${job.stack}/${job.seed}',
      };
      expect(runs, hasLength(plan.length), reason: 'a run is listed twice');
      for (final stack in compatTagStacks['v1.0.0']!) {
        expect(
          stackSeeds.containsKey(stack),
          isTrue,
          reason: 'no seeds: $stack',
        );
      }
    },
  );

  test('every run draws by the one mix its api, stack and seed name', () {
    expect(compatMixes.keys.toSet(), {
      'fixture',
      'edge',
      'edgeSealed',
      'chunk64',
      'chunkEnc',
      'oneChunk',
    });
    for (final job in fixturePlan()) {
      expect(
        job.mixName,
        mixNameOf(compatTags[job.tag]!.api, job.stack, job.seed),
        reason: '${job.stack} ${job.seed}',
      );
      expect(
        identical(
          job.mix,
          opMixOf(compatTags[job.tag]!.api, job.stack, job.seed),
        ),
        isTrue,
        reason: '${job.stack} ${job.seed}',
      );
    }
  });

  test('chunked64 holds only its own seeds; the default stacks hold no chunk64 seed', () {
    expect(stackSeeds['chunked64'], chunk64Seeds);
    expect(stackSeeds['chunkedEncrypted'], chunkEncSeeds);
    final defaults = [...fixtureSeeds, ...edgeSeeds];
    for (final stack in ['plain', 'chunked', 'encrypted']) {
      expect(stackSeeds[stack], defaults, reason: stack);
      expect(stackSeeds[stack]!.where(chunk64Seeds.contains), isEmpty);
    }
  });

  test('a seed in no set has no mix', () {
    expect(() => mixNameOf(1, 'plain', 9), throwsArgumentError);
    expect(() => opMixOf(2, 'encrypted', 999), throwsArgumentError);
  });
}
