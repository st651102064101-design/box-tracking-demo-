import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import 'package:smarttrace_pda/controllers/app_controller.dart';
import 'package:smarttrace_pda/screens/transfer_screen.dart';
import 'package:smarttrace_pda/services/i18n.dart';

import 'app_controller_test.dart' show FakeApi, makeController;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('after an RFID sweep a button leads to the shelf and puts away',
      (tester) async {
    tester.view.physicalSize = const Size(480, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final api = FakeApi();
    final c = await makeController(api);
    c.debugHasIntegratedRfid = true;
    c.S!.locations['A-1'] = {
      'wh': 'WH-1', 'zone': 'A', 'rack': 'R-01', 'shelf': '1', 'slot': '01'
    };
    c.goPutaway();
    c.setScanInputMode(ScanInputMode.rfid);

    await tester.pumpWidget(MultiProvider(
      providers: [
        ChangeNotifierProvider<AppController>.value(value: c),
        ChangeNotifierProvider<LocaleController>.value(
            value: LocaleController(c.prefs)),
      ],
      child: const MaterialApp(
          home: Scaffold(body: TransferScreen(putaway: true))),
    ));
    await tester.pump();
    expect(find.textContaining('จัดเก็บลงแร็ค'), findsNothing,
        reason: 'nothing found yet');

    c.transferRfidHits.addAll(['CRT-02', 'CRT-03']);
    c.setScanInputMode(ScanInputMode.barcode);
    c.setScanInputMode(ScanInputMode.rfid); // rebuild with the finds
    await tester.pump();

    await tester.tap(find.text('จัดเก็บลงแร็ค (2)'));
    await tester.pump();
    await tester.pump();
    expect(c.shelfStep, isTrue);

    // The trigger now reads the shelf barcode, with the finds kept.
    c.deliverBarcode('A-1');
    await tester.pump();
    expect(c.transferRfidHits, ['CRT-02', 'CRT-03']);

    await tester.tap(find.text('ยืนยันจัดเก็บ (2)'));
    await tester.pump();
    await tester.pump();

    expect(api.putawayCalls.map((p) => p['tag']), ['CRT-02', 'CRT-03']);
    expect(api.putawayCalls.first['rack'], 'R-01');
    expect(c.shelfStep, isFalse);
    expect(c.transferRfidHits, isEmpty);

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 3));
  });
}
