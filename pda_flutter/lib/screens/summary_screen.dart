import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../controllers/app_controller.dart';
import '../services/box_summary.dart';
import '../services/i18n.dart';
import '../theme.dart';
import '../widgets/common.dart';

/// "สรุปคลัง" — a short count of this warehouse for a quick look on the floor.
class SummaryScreen extends StatelessWidget {
  const SummaryScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final c = context.watch<AppController>();
    final loc = context.watch<LocaleController>();
    final bottom = MediaQuery.of(context).padding.bottom;
    final s = BoxSummary.of(c.S?.boxes ?? const [], warehouseId: c.wh);

    Widget row(String label, int n, Color color) => Padding(
          padding: const EdgeInsets.symmetric(vertical: 10),
          child: Row(
            children: [
              Expanded(
                  child: Text(loc.t(label),
                      style: const TextStyle(
                          fontSize: 15, fontWeight: FontWeight.w600))),
              Text('$n',
                  style: TextStyle(
                      fontSize: 22, fontWeight: FontWeight.w800, color: color)),
            ],
          ),
        );

    return AutoHideHeader(
      header: StickyHeader(
        onBack: c.backToHome,
        title: Text(loc.t('สรุปคลัง')),
        subtitle: Text(c.selWhName),
      ),
      body: ListView(
        padding: EdgeInsets.fromLTRB(16, 15, 16, bottom + 20),
        children: [
          Panel(
            child: Column(
              children: [
                row('ในคลัง', s.inWarehouse, C.ink),
                row('รอจัดเก็บ', s.awaitingPutaway, C.menuOrange),
                row('ออกอยู่กับลูกค้า', s.out, C.menuBlue),
                row('เลยกำหนดคืน', s.overdue, C.red),
                row('พักใช้งาน', s.onHold, C.muted),
                row('ชำรุด', s.damaged, C.red),
                row('สูญหาย', s.lost, C.red),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
