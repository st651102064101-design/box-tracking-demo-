import '../models/box.dart';

/// Counts for the summary screen, computed from the box list already on the
/// terminal. Pure, so it is unit-tested without a device.
class BoxSummary {
  final int inWarehouse;
  final int awaitingPutaway;
  final int out;
  final int overdue;
  final int onHold;
  final int damaged;
  final int lost;

  const BoxSummary({
    required this.inWarehouse,
    required this.awaitingPutaway,
    required this.out,
    required this.overdue,
    required this.onHold,
    required this.damaged,
    required this.lost,
  });

  /// [warehouseId] limits the counts to one warehouse; empty counts all.
  /// [now] is injected so overdue is testable.
  factory BoxSummary.of(Iterable<Box> boxes,
      {String warehouseId = '', DateTime? now}) {
    final clock = now ?? DateTime.now();
    var inWh = 0, waiting = 0, out = 0, late = 0, hold = 0, dmg = 0, lost = 0;
    for (final b in boxes) {
      // A box whose warehouse is unknown is not dropped: the home screen counts
      // it, so this must too (see Box.currentWh: don't know, don't block).
      final where = b.currentWh;
      if (warehouseId.isNotEmpty && where.isNotEmpty && where != warehouseId) {
        continue;
      }
      switch (b.status) {
        case 'warehouse':
          inWh++;
          if (b.awaitingPutaway) waiting++;
          break;
        case 'out':
          out++;
          final due = DateTime.tryParse(b.dueAt ?? '');
          if (due != null && due.isBefore(clock)) late++;
          break;
        case 'hold':
          hold++;
          break;
        case 'damage':
          dmg++;
          break;
        case 'lost':
          lost++;
          break;
      }
    }
    return BoxSummary(
      inWarehouse: inWh,
      awaitingPutaway: waiting,
      out: out,
      overdue: late,
      onHold: hold,
      damaged: dmg,
      lost: lost,
    );
  }
}
