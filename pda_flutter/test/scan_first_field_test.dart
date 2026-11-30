import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:smarttrace_pda/services/i18n.dart';
import 'package:smarttrace_pda/widgets/common.dart';

import 'app_controller_test.dart' show FakeApi, makeController;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('a shelf scan field takes scans but no keyboard until tapped',
      (tester) async {
    final c = await makeController(FakeApi());
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Column(children: [
          LocationScanField(
              controller: c,
              loc: LocaleController(c.prefs),
              onConfirmed: (_) {}),
          const SizedBox(height: 200, child: Text('elsewhere')),
        ]),
      ),
    ));
    await tester.pump();
    TextField field() => tester.widget<TextField>(find.byType(TextField));

    expect(field().keyboardType, TextInputType.none);
    expect(field().focusNode!.hasFocus, isTrue,
        reason: 'the wedge still needs a focused field');

    await tester.tap(find.byType(TextField));
    await tester.pump();
    await tester.pump();
    expect(field().keyboardType, TextInputType.text);
    expect(field().focusNode!.hasFocus, isTrue);

    await tester.tap(find.text('elsewhere'));
    await tester.pump();
    await tester.pump();
    expect(field().keyboardType, TextInputType.none);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 3));
  });

  test('no screen field raises the keyboard by itself', () {
    // Any TextField that grabs focus on arrival must keep the keyboard down.
    final offenders = <String>[];
    for (final f in Directory('lib/screens').listSync().whereType<File>()) {
      final src = f.readAsStringSync();
      for (final m in RegExp(r'\bTextField\(').allMatches(src)) {
        final head = src.substring(
            m.start, (m.start + 400).clamp(0, src.length));
        if (head.contains('autofocus: true') &&
            !head.contains('TextInputType.none')) {
          offenders.add(f.path);
        }
      }
    }
    expect(offenders, isEmpty, reason: 'use ScanFirstField');
  });
}
