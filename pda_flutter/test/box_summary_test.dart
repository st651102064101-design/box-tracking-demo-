import 'package:flutter_test/flutter_test.dart';
import 'package:smarttrace_pda/models/box.dart';
import 'package:smarttrace_pda/services/box_summary.dart';

Box b(String status, {Map<String, dynamic> loc = const {}, String? due}) =>
    Box({'tag': 'x', 'status': status, 'location': loc, 'dueAt': due});

void main() {
  final now = DateTime.utc(2026, 12, 1);
  test('counts each status and the waiting-for-shelf boxes', () {
    final s = BoxSummary.of([
      b('warehouse', loc: {'wh': 'WH-1', 'zone': 'A', 'rack': 'R-01'}),
      b('warehouse', loc: {'wh': 'WH-1'}),
      b('out', due: '2026-11-20T00:00:00Z'),
      b('out', due: '2026-12-10T00:00:00Z'),
      b('hold'),
      b('damage'),
      b('lost'),
    ], now: now);
    expect(
      [s.inWarehouse, s.awaitingPutaway, s.out, s.overdue, s.onHold, s.damaged, s.lost],
      [2, 1, 2, 1, 1, 1, 1],
    );
  });

  test('a warehouse filter keeps only that warehouse', () {
    final s = BoxSummary.of([
      b('warehouse', loc: {'wh': 'WH-1', 'zone': 'A', 'rack': 'R-01'}),
      b('warehouse', loc: {'wh': 'WH-2', 'zone': 'A', 'rack': 'R-01'}),
    ], warehouseId: 'WH-1', now: now);
    expect(s.inWarehouse, 1);
  });

  test('a box with no known warehouse still counts, as on the home screen', () {
    final s = BoxSummary.of([b('warehouse')], warehouseId: 'WH-1', now: now);
    expect(s.inWarehouse, 1);
  });
}
