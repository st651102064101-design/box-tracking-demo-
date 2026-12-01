import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:smarttrace_pda/controllers/app_controller.dart';
import 'package:smarttrace_pda/screens/cycle_count_screen.dart';
import 'package:smarttrace_pda/services/i18n.dart';
import 'package:smarttrace_pda/widgets/scan_capture.dart';
import 'package:smarttrace_pda/widgets/scan_prompt_card.dart';
import 'app_controller_test.dart' show FakeApi, makeController;

class CountApi extends FakeApi {
  final scans = <List<String>>[];
  final counted = <String>[];
  Map<String, dynamic> session() => {
        'id': 'CC-TEST',
        'zone': '',
        'expected': ['CRT-01'],
        'counted': List.of(counted),
        'missing': ['CRT-01'],
        'unexpected': [],
        'summary': {
          'expected': 1,
          'counted': counted.length,
          'missing': 1,
          'unexpected': 0
        },
      };
  @override
  Future<Map<String, dynamic>> openCycleCount(
          {required String wh, String zone = ''}) async =>
      session();
  @override
  Future<Map<String, dynamic>> cycleCountScan(
      String id, List<String> tags) async {
    scans.add(List.of(tags));
    counted.addAll(tags);
    return session();
  }

  @override
  Future<Map<String, dynamic>> closeCycleCount(String id) async {
    counted.clear();
    return session();
  }
}

void main() {
  testWidgets(
      'RFID selection disables wedge capture and barcode selection submits exactly once',
      (tester) async {
    final api = CountApi();
    final c = await makeController(api);
    c.debugHasIntegratedRfid = true;
    c.goCycleCount();
    await tester.pumpWidget(MultiProvider(
      providers: [
        ChangeNotifierProvider<AppController>.value(value: c),
        ChangeNotifierProvider<LocaleController>.value(
            value: LocaleController(c.prefs)),
      ],
      child: const MaterialApp(home: Scaffold(body: CycleCountScreen())),
    ));
    await tester.pump();
    await tester.pump();
    expect(find.byType(ScanPromptCard), findsOneWidget);
    expect(find.text('กดปุ่ม SCANNER ที่เครื่อง'), findsOneWidget);
    c.setScanInputMode(ScanInputMode.rfid);
    await tester.pump();
    expect(find.text('เหนี่ยวไกเพื่ออ่านแท็ก RFID'), findsOneWidget);
    expect(find.text('กดปุ่ม SCANNER ที่เครื่อง'), findsNothing);
    expect(
        tester.widget<ScanCapture>(find.byType(ScanCapture)).enabled, isFalse);
    await tester.enterText(find.byType(TextField), 'CRT-01');
    await tester.pump(const Duration(milliseconds: 250));
    expect(api.scans, isEmpty,
        reason: 'barcode must not POST while RFID is selected');
    c.setScanInputMode(ScanInputMode.barcode);
    await tester.pump();
    await tester.enterText(find.byType(TextField), 'CRT-01');
    await tester.pump();
    expect(api.scans, [
      ['CRT-01']
    ]);
    await tester.pumpWidget(const SizedBox());
    c.dispose();
  });

  testWidgets('a tag counted last round can be read again after closing it',
      (tester) async {
    tester.view.physicalSize = const Size(480, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final api = CountApi();
    final c = await makeController(api);
    c.debugHasIntegratedRfid = true;
    c.goCycleCount();
    c.setScanInputMode(ScanInputMode.rfid);
    await tester.pumpWidget(MultiProvider(
      providers: [
        ChangeNotifierProvider<AppController>.value(value: c),
        ChangeNotifierProvider<LocaleController>.value(
            value: LocaleController(c.prefs)),
      ],
      child: const MaterialApp(home: Scaffold(body: CycleCountScreen())),
    ));
    await tester.pump();
    await tester.pump();

    c.debugReaderTag('CRT-02');
    await tester.pump();
    await tester.pump();
    expect(api.scans, [
      ['CRT-02']
    ]);

    await tester.tap(find.text('ปิดรอบและบันทึกผล'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('ปิดรอบ'));
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));

    c.debugReaderTag('CRT-02');
    await tester.pump();
    await tester.pump();
    expect(api.scans, [
      ['CRT-02'],
      ['CRT-02']
    ]);

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 3));
    c.dispose();
  });

  testWidgets('a fresh round after closing has no close button until scanned',
      (tester) async {
    tester.view.physicalSize = const Size(480, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final api = CountApi();
    final c = await makeController(api);
    c.debugHasIntegratedRfid = true;
    c.goCycleCount();
    c.setScanInputMode(ScanInputMode.rfid);
    await tester.pumpWidget(MultiProvider(
      providers: [
        ChangeNotifierProvider<AppController>.value(value: c),
        ChangeNotifierProvider<LocaleController>.value(
            value: LocaleController(c.prefs)),
      ],
      child: const MaterialApp(home: Scaffold(body: CycleCountScreen())),
    ));
    await tester.pump();
    await tester.pump();
    expect(find.text('ปิดรอบและบันทึกผล'), findsNothing,
        reason: 'nothing counted yet');

    c.debugReaderTag('CRT-02');
    await tester.pump();
    await tester.pump();
    expect(find.text('ปิดรอบและบันทึกผล'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 3));
    c.dispose();
  });
}
