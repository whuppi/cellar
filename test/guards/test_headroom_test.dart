// vm-only: reads the report of a run, as tool/test_headroom.dart does.
@TestOn('vm')
library;

import 'package:test/test.dart';

import '../../tool/test_headroom.dart';

void main() {
  const start = '{"type":"testStart","test":{"id":1,"name":"slow"}}';
  const other = '{"type":"testStart","test":{"id":2,"name":"broken"}}';
  const late =
      '{"type":"error","testID":1,"error":"TimeoutException after '
      '0:00:02.499000: Test timed out after 2.4 seconds. See the docs."}';
  const failure = '{"type":"error","testID":2,"error":"Expected: 1"}';
  const after = '{"type":"error","testID":1,"error":"Bad state: too late"}';
  const done = '{"type":"done","success":false,"time":7400}';

  test('a test the runner ended is over half, with the half it had', () {
    final said = headroomOf([start, late, after, done]);
    expect(said.over, ['slow: more than 2.4 seconds']);
    expect(said.failed, isEmpty);
    expect((said.ran, said.seconds, said.ended), (1, 7, true));
  });

  test('a failure is no finding about time, and is named', () {
    final said = headroomOf([start, other, failure, done]);
    expect(said.over, isEmpty);
    expect(said.failed, ['broken']);
  });

  test('a report with no end is not judged', () {
    expect(headroomOf([start]).ended, isFalse);
    expect(headroomOf(const []).ran, 0);
  });
}
