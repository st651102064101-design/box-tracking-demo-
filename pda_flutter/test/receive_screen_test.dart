import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import 'package:smarttrace_pda/controllers/app_controller.dart';
import 'package:smarttrace_pda/screens/home_screen.dart';
import 'package:smarttrace_pda/screens/receive_screen.dart';
import 'package:smarttrace_pda/services/i18n.dart';
import 'package:smarttrace_pda/services/rfid_service.dart';

import 'app_controller_test.dart' show FakeApi, makeController;

class InvReceiveApi extends ReceiveApi {
  final boxItems = <Map<String, dynamic>>[];
  final created = <String>[];
  @override
  Future<String> activeSystemId() async => 'inventory';
  @override
  Future<Map<String, dynamic>> createItem(
      {required String name, String category = ''}) async {
    created.add(name);
    return {'id': 'ITM-0001', 'name': name, 'category': category};
  }
  @override
  Future<void> putBoxItems(String tag, List<Map<String, dynamic>> items) async {
    boxItems.add({'tag': tag, 'items': items});
  }

}

class ReceiveApi extends FakeApi {
  final calls = <Map<String, dynamic>>[];
  final types = <Map<String, String>>[];
  final pos = <Map<String, dynamic>>[];
  @override
  Future<List<Map<String, dynamic>>> listOpenPurchaseOrders() async => pos;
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
    List<Map<String, String>> items = const [],
    String? poId,
  }) async {
    calls.add({
      'poId': poId,
      'items': items,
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

  testWidgets('unknown tags list nearest first, pair by barcode or auto name',
      (tester) async {
    _tall(tester);
    final api = ReceiveApi();
    final c = await makeController(api);
    c.debugHasIntegratedRfid = true;
    c.S!.boxtypes.clear();
    c.goReceive();
    c.setScanInputMode(ScanInputMode.rfid);
    await tester.pumpWidget(_wrap(c, const ReceiveScreen()));
    await tester.pump();

    RfidTagRead read(String epc, int rssi) =>
        RfidTagRead(epc: epc, rssi: rssi, readAt: DateTime.now());
    const far = 'E2000000000000000000A001';
    const near = 'E2000000000000000000A002';
    c.debugReceiveBatch(
        [read(far, -70), read(near, -30), read(far, -65)]);
    await tester.pump();
    expect(c.receiveTagsByStrength, [near, far]);
    expect(find.text('ยืนยันรับเข้า (2)'), findsOneWidget);

    await tester.tap(find.text('ยิงบาร์โค้ด').first);
    await tester.pump();
    c.deliverBarcode('crate-7');
    await tester.pump();
    expect(c.receiveTagNames[near], 'crate-7');
    expect(c.receivePairEpc, isNull);

    // A removed neighbour tag does not come back on the next sweep.
    c.debugReceiveBatch([read('E2000000000000000000A003', -80)]);
    c.removeReceiveTag('E2000000000000000000A003');
    c.debugReceiveBatch([read('E2000000000000000000A003', -20)]);
    await tester.pump();
    expect(c.receiveTags.length, 2);

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('new tags are sent to be bound', (tester) async {
    _tall(tester);
    final api = ReceiveApi();
    final c = await makeController(api);
    c.debugHasIntegratedRfid = true;
    c.S!.boxtypes['BT-CRT'] = {'id': 'BT-CRT', 'name': 'ลัง'};
    c.goReceive();
    c.setScanInputMode(ScanInputMode.rfid);
    await tester.pumpWidget(_wrap(c, const ReceiveScreen()));
    await tester.pump();
    c.debugReceiveBatch(
        [
      RfidTagRead(
          epc: 'E2000000000000000000A001', rssi: -40, readAt: DateTime.now())
    ]);
    await tester.pump();
    await tester.tap(find.text('ลัง'));
    await tester.pump();
    await tester.tap(find.text('ยืนยันรับเข้า (1)'));
    await tester.pump();
    await tester.pump();
    expect(api.calls.single['items'], [
      {'epc': 'E2000000000000000000A001'}
    ]);
    expect(c.receiveTags, isEmpty);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('a batch can be checked against an open PO', (tester) async {
    _tall(tester);
    final api = ReceiveApi()
      ..pos.add({'id': 'PO-0007', 'supplier': 'ABC'});
    final c = await makeController(api);
    c.S!.boxtypes['BT-CRT'] = {'id': 'BT-CRT', 'name': 'ลังพลาสติก 60L'};
    c.goReceive();
    c.setScanInputMode(ScanInputMode.barcode);
    await tester.pumpWidget(_wrap(c, const ReceiveScreen()));
    await tester.pump();
    await tester.pump();

    await tester.tap(find.text('PO-0007'));
    await tester.pump();
    c.deliverBarcode('box-021');
    await tester.pump();
    await tester.tap(find.text('ลังพลาสติก 60L'));
    await tester.pump();
    await tester.tap(find.text('ยืนยันรับเข้า (1)'));
    await tester.pump();
    await tester.pump();

    expect(api.calls.single['poId'], 'PO-0007');
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('with no connection, new goods wait in the outbox', (tester) async {
    _tall(tester);
    final api = _OfflineReceiveApi();
    final c = await makeController(api);
    c.S!.boxtypes['BT-CRT'] = {'id': 'BT-CRT', 'name': 'ลัง'};
    c.goReceive();
    c.setScanInputMode(ScanInputMode.barcode);
    await tester.pumpWidget(_wrap(c, const ReceiveScreen()));
    await tester.pump();
    c.deliverBarcode('box-030');
    await tester.pump();
    await tester.tap(find.text('ลัง'));
    await tester.pump();
    await tester.tap(find.text('ยืนยันรับเข้า (1)'));
    await tester.pump();
    await tester.pump();

    expect(c.outbox.single.type, 'receive');
    expect(c.outbox.single.tags, ['box-030']);
    expect(c.outbox.single.boxType, 'BT-CRT');
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 3));
  });
  testWidgets('in Inventory the item named on the page goes into each new box',
      (tester) async {
    _tall(tester);
    final api = InvReceiveApi();
    final c = await makeController(api);
    c.S!.boxtypes['BT-CRT'] = {'id': 'BT-CRT', 'name': 'ลังพลาสติก 60L'};
    c.goReceive();
    c.setScanInputMode(ScanInputMode.barcode);
    await tester.pumpWidget(_wrap(c, const ReceiveScreen()));
    await tester.pump();
    await tester.pump();

    c.deliverBarcode('box-031');
    await tester.pump();
    await tester.tap(find.text('ลังพลาสติก 60L'));
    await tester.pump();
    await tester.enterText(find.byKey(const Key('rcvItemName')), 'ยาพารา');
    await tester.pump();
    await tester.tap(find.text('ยืนยันรับเข้า (1)'));
    await tester.pump();
    await tester.pump();

    expect(api.created, ['ยาพารา']);
    expect(api.calls.single['poId'], startsWith('PO-'));
    expect(api.boxItems.single, {
      'tag': 'box-031',
      'items': [{'itemId': 'ITM-0001', 'qty': 1}],
    });
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 3));
  });

}

class _OfflineReceiveApi extends FakeApi {
  @override
  Future<Map<String, dynamic>> gateReceive({
    required List<String> tags,
    required int gate,
    List<Map<String, String>> items = const [],
    String? boxType,
    String? supplier,
    String? employeeId,
    String? recorder,
    String? poId,
  }) async {
    throw const SocketException('offline');
  }

}
