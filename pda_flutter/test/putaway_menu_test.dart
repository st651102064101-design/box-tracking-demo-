import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import 'package:smarttrace_pda/controllers/app_controller.dart';
import 'package:smarttrace_pda/models/box.dart';
import 'package:smarttrace_pda/screens/more_hub_screen.dart';
import 'package:smarttrace_pda/services/i18n.dart';
import 'package:smarttrace_pda/widgets/common.dart';

import 'app_controller_test.dart' show FakeApi, makeController;

Widget _wrap(AppController c) => MultiProvider(
      providers: [
        ChangeNotifierProvider<AppController>.value(value: c),
        ChangeNotifierProvider<LocaleController>.value(
            value: LocaleController(c.prefs)),
      ],
      child: const MaterialApp(home: Scaffold(body: MoreHubScreen())),
    );

Future<void> _tall(WidgetTester tester) async {
  tester.view.physicalSize = const Size(800, 2400);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('barcode handheld offers putaway, move and bin check',
      (tester) async {
    await _tall(tester);
    final c = await makeController(FakeApi());
    c.debugHasIntegratedRfid = false;
    await tester.pumpWidget(_wrap(c));
    await tester.pump();

    expect(find.text('จัดเก็บเข้าชั้น'), findsOneWidget);
    expect(find.text('ย้ายตำแหน่ง'), findsOneWidget);
    expect(find.text('เช็คช่อง'), findsOneWidget);
    // Registering ends in binding a tag, which needs a reader.
    expect(find.text('ลงทะเบียนกล่องใหม่'), findsNothing);

    await tester.tap(find.text('จัดเก็บเข้าชั้น'));
    expect(c.screen, Screen.putaway);
  });

  testWidgets('RFID handheld also offers registering a box', (tester) async {
    await _tall(tester);
    final c = await makeController(FakeApi());
    c.debugHasIntegratedRfid = true;
    await tester.pumpWidget(_wrap(c));
    await tester.pump();

    expect(find.text('ลงทะเบียนกล่องใหม่'), findsOneWidget);
  });

  test('only a warehouse box with no zone or rack is waiting for putaway', () {
    Box box(String status, Map<String, dynamic> location) =>
        Box({'tag': 'b', 'status': status, 'location': location});

    expect(box('warehouse', {}).awaitingPutaway, isTrue);
    expect(box('warehouse', {'wh': 'WH-1', 'zone': '', 'rack': ''})
        .awaitingPutaway, isTrue);
    expect(box('warehouse', {'wh': 'WH-1', 'zone': 'A', 'rack': 'R-01'})
        .awaitingPutaway, isFalse);
    expect(box('out', {}).awaitingPutaway, isFalse);
  });

  testWidgets('a DataWedge intent scan reaches the shelf field', (tester) async {
    final c = await makeController(FakeApi());
    c.screen = Screen.putaway;
    c.S!.locations['A-1'] = {
      'wh': 'WH-1', 'zone': 'A', 'rack': 'R-01', 'shelf': '1', 'slot': '01'
    };
    c.setScanInputMode(ScanInputMode.barcode);
    Map<String, String>? got;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: LocationScanField(
          controller: c,
          loc: LocaleController(c.prefs),
          onConfirmed: (l) => got = l,
        ),
      ),
    ));
    await tester.pump();

    c.deliverBarcode('A-1');
    await tester.pump();

    expect(got?['rack'], 'R-01');
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 3));
  });
}
