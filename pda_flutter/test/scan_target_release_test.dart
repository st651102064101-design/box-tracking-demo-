import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import 'package:smarttrace_pda/controllers/app_controller.dart';
import 'package:smarttrace_pda/widgets/scan_capture.dart';

import 'app_controller_test.dart' show FakeApi, makeController;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('a closed scan screen gives the DataWedge scan back',
      (tester) async {
    final c = await makeController(FakeApi());
    final seen = <String>[];
    Widget app(Widget child) => ChangeNotifierProvider<AppController>.value(
        value: c, child: MaterialApp(home: Scaffold(body: child)));

    await tester.pumpWidget(
        app(ScanCapture(onScan: seen.add, child: const SizedBox.expand())));
    await tester.pump();
    await tester.pumpWidget(app(const SizedBox()));
    await tester.pump();

    c.goTrack();
    c.setScanInputMode(ScanInputMode.barcode);
    c.deliverBarcode('CRT-02');
    await tester.pump();

    expect(c.trackBarcodeHits, ['CRT-02']);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 3));
  });
}
