import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import 'package:smarttrace_pda/controllers/app_controller.dart';
import 'package:smarttrace_pda/screens/home_screen.dart';
import 'package:smarttrace_pda/screens/receive_screen.dart';
import 'package:smarttrace_pda/services/i18n.dart';

import 'app_controller_test.dart' show FakeApi, makeController;

class ReceiveApi extends FakeApi {
  final calls = <Map<String, dynamic>>[];
  final types = <Map<String, String>>[];
  @override
  Future<Map<String, dynamic>> createBoxType(
      {required String name, String dim = ''}) async {
    types.add({'name': name, 'dim': dim});
    return {'id': 'BT-009', 'name': name};
  }

  @override
  Future<Map<String, dynamic>> gateReceive({
    required List<String> tags,
    required int gate,
    String? boxType,
    String? supplier,
    String? employeeId,
    String? recorder,
  }) async {
    calls.add({
      'tags': tags,
      'gate': gate,
      'boxType': boxType,
      'supplier': supplier,
      'employeeId': employeeId,
    });
    return {'ok': true, 'count': tags.length, 'created': tags, 'rejected': []};
  }
}

Widget _wrap(AppController c, Widget child) => MultiProvider(
      providers: [
        ChangeNotifierProvider<AppController>.value(value: c),
        ChangeNotifierProvider<LocaleController>.value(
            value: LocaleController(c.prefs)),
      ],
      child: MaterialApp(home: Scaffold(body: child)),
    );

void _tall(WidgetTester tester) {
  tester.view.physicalSize = const Size(480, 1600);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('home keeps Receive and Return apart', (tester) async {
    _tall(tester);
    final c = await makeController(FakeApi());
    c.confirmPost('WH-1', 3);
    await tester.pumpWidget(_wrap(c, const HomeScreen()));
    await tester.pump();

    expect(find.text('รับคืน'), findsOneWidget);
    await tester.tap(find.text('รับเข้า'));
    expect(c.screen, Screen.receive);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('scan new boxes, pick a type and receive them', (tester) async {
    _tall(tester);
    final api = ReceiveApi();
    final c = await makeController(api);
    c.S!.boxtypes['BT-CRT'] = {'id': 'BT-CRT', 'name': 'ลังพลาสติก 60L'};
    c.goReceive();
    c.setScanInputMode(ScanInputMode.barcode);
    await tester.pumpWidget(_wrap(c, const ReceiveScreen()));
    await tester.pump();

    c.deliverBarcode('box-011');
    await tester.pump(const Duration(milliseconds: 500));
    c.deliverBarcode('box-012');
    await tester.pump();
    expect(find.text('box-011'), findsOneWidget);

    await tester.tap(find.text('ลังพลาสติก 60L'));
    await tester.pump();
    await tester.tap(find.text('ยืนยันรับเข้า (2)'));
    await tester.pump();
    await tester.pump();

    expect(api.calls.single['tags'], ['box-011', 'box-012']);
    expect(api.calls.single['boxType'], 'BT-CRT');
    expect(api.calls.single['employeeId'], 'EMP-0001');
    expect(find.text('box-011'), findsNothing, reason: 'the batch is done');
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('new barcodes cannot be sent without a type', (tester) async {
    _tall(tester);
    final api = ReceiveApi();
    final c = await makeController(api);
    c.S!.boxtypes['BT-CRT'] = {'id': 'BT-CRT', 'name': 'ลังพลาสติก 60L'};
    c.S!.boxtypes['BT-TOTE'] = {'id': 'BT-TOTE', 'name': 'โทเทอ'};
    c.goReceive();
    c.setScanInputMode(ScanInputMode.barcode);
    await tester.pumpWidget(_wrap(c, const ReceiveScreen()));
    await tester.pump();
    c.deliverBarcode('box-013');
    await tester.pump();

    await tester.tap(find.text('ยืนยันรับเข้า (1)'));
    await tester.pump();
    expect(api.calls, isEmpty);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('a new box type can be added while receiving', (tester) async {
    _tall(tester);
    final api = ReceiveApi();
    final c = await makeController(api);
    c.goReceive();
    c.setScanInputMode(ScanInputMode.barcode);
    await tester.pumpWidget(_wrap(c, const ReceiveScreen()));
    await tester.pump();
    c.deliverBarcode('box-020');
    await tester.pump();

    await tester.tap(find.text('ประเภทใหม่'));
    await tester.pumpAndSettle();
    await tester.enterText(
        find
            .descendant(
                of: find.byType(AlertDialog), matching: find.byType(TextField))
            .first,
        'ถังน้ำมัน');
    await tester.tap(find.text('บันทึกประเภท'));
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    expect(api.types.single['name'], 'ถังน้ำมัน');

    await tester.tap(find.text('ยืนยันรับเข้า (1)'));
    await tester.pump();
    await tester.pump();
    expect(api.calls.single['boxType'], 'BT-009');
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 3));
  });
}
