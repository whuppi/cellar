// vm-only: the tool reads files with dart:io.
@TestOn('vm')
library;

import 'package:test/test.dart';

import '../../tool/member_graph.dart';

const _sample = '''
class Sample {
  int _count = 0;
  String label = '';
  Sample();
  void bump() {
    _count++;
    reset();
  }
  void reset() {
    final label = 'x';
    _count = 0;
  }
  int get total => _count + helper(2);
  int helper(int n) => n * 2;
  void shadow() {
    var reset = 0;
    reset++;
  }
}
''';

void main() {
  test('reads a small class: calls, field writes and shadowing', () {
    final graph = memberGraph(_sample, 'Sample');
    expect(graph.reads['bump'], {'_count', 'reset'});
    expect(graph.writes['bump'], {'_count'});
    expect(graph.reads['reset'], {'_count'});
    expect(graph.writes['reset'], {'_count'});
    expect(graph.reads['total'], {'_count', 'helper'});
    expect(graph.reads['helper'], isEmpty);
    expect(graph.reads['shadow'], isEmpty, reason: 'a local shadows reset');
    expect(graph.writes['shadow'], isEmpty);
  });

  test('a map of parts lists the reads that cross parts', () {
    final graph = memberGraph(_sample, 'Sample');
    final edges = crossingEdges(graph, parsePartMap('bump\tA\nreset\tB\n'));
    expect(edges, ['bump (A) -> reset (B)']);
  });
}
