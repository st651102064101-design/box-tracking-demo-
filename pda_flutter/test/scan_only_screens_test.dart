import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Which screens are allowed to hold a typable field, and why.
///
/// The rule is not "no text fields anywhere" — it is that a code identifying a
/// box the operator is *holding* must come from the imager, because a
/// hand-keyed one is indistinguishable from a scanned one and wrong in ways
/// nobody notices until the box is missing. A field for finding a box the
/// operator cannot see is a different thing entirely, and stays.
void main() {
  /// Screens whose only box-code entry is a scan. A TextField appearing in one
  /// of these is the regression this guards against.
  const scanOnly = [
    'lib/screens/cycle_count_screen.dart',
    'lib/screens/rfid_input_screen.dart',
    // Picking a target used to accept a typed code or box-type search. Now
    // it only ever resolves a scanned code (a picking ticket or an existing
    // pallet label carries a real one); with nothing to scan the operator
    // taps a box straight off a browsable list instead of typing to filter.
    'lib/screens/rfid_locate_screen.dart',
  ];

  /// Screens that keep a field on purpose, with the reason. Listed rather than
  /// merely un-checked so that removing one is a deliberate edit to this list
  /// and not an oversight.
  const keepsAField = {
    'lib/screens/receive_screen.dart':
        'the supplier name — free text; box codes come only from scans',
    'lib/screens/track_screen.dart':
        'search — the box is not in hand, that is why you are looking it up',
    'lib/screens/transfer_screen.dart':
        'the list-picker filter, for a box whose label will not scan',
    'lib/screens/box_register_screen.dart':
        'a brand-new box has no sticker yet, so its code must be typed once',
    'lib/screens/device_setup_screen.dart':
        'server url and credentials — not a box code at all',
    'lib/screens/login_screen.dart':
        'employee id entry on request — the typed route still checks the '
            'employee PIN before starting a session',
    'lib/screens/scan_screen.dart':
        'plate and driver on the vehicle form — nothing there is a box code, '
            'and the scan step itself has had no field since ScanCapture',
    'lib/screens/hold_release_screen.dart':
        'the hold/damage reason — free-text notes, not an identifying code',
    'lib/screens/tag_read_write_screen.dart':
        'the data to write into a tag (EPC/User/password) — the tag itself '
            'is picked by an RFID read, never by a typed code',
  };

  test('scan-only screens have no typable field at all', () {
    final offenders = <String>[];
    for (final path in scanOnly) {
      final src = File(path).readAsStringSync();
      if (src.contains('TextField(')) offenders.add(path);
      // ScanCapture is how they take a barcode instead.
      if (!src.contains('ScanCapture(')) {
        offenders.add('$path (no ScanCapture — how does it scan?)');
      }
    }
    expect(offenders, isEmpty,
        reason: 'a hand-keyed box code looks exactly like a scanned one');
  });

  test('every screen with a text field is one we decided to keep', () {
    final undeclared = <String>[];
    for (final f in Directory('lib/screens').listSync().whereType<File>()) {
      final path = f.path.replaceAll('\\', '/');
      if (!path.endsWith('.dart')) continue;
      if (!f.readAsStringSync().contains('TextField(')) continue;
      if (keepsAField.containsKey(path)) continue;
      undeclared.add(path);
    }
    expect(undeclared, isEmpty,
        reason: 'a new typable field needs a reason recorded in keepsAField, '
            'or it should be a ScanCapture');
  });

  /// Screens that read/set ScanInputMode.rfid without the shared toggle, and
  /// why: they don't actually offer the operator a choice between barcode
  /// and RFID on a given step, so there's no switch to show.
  const noToggleNeeded = {
    'lib/screens/rfid_locate_screen.dart':
        'find-by-scan only now (no RFID toggle on the pick step — see the '
            'module docstring); it flips ScanInputMode.rfid itself once a '
            'target (or, in Multi-Track, a list of targets) is picked, purely '
            'to arm the trigger for the locate/locateMulti step that follows, '
            'never as an operator-visible mode choice',
  };

  /// Barcode and RFID are different jobs — one narrow beam at arm's length
  /// versus a sweep of everything within metres. A screen that offers both
  /// has to let the operator say which is armed, because that decides what a
  /// trigger pull does. Every one of them uses the same shared control, so
  /// the switch looks and behaves identically wherever it appears.
  test('every dual-mode screen carries the shared mode toggle', () {
    final offenders = <String>[];
    for (final f in Directory('lib/screens').listSync().whereType<File>()) {
      final path = f.path.replaceAll('\\', '/');
      if (!path.endsWith('.dart')) continue;
      if (noToggleNeeded.containsKey(path)) continue;
      final src = f.readAsStringSync();
      // Reads the RFID mode to decide what to show or do = offers both.
      if (!src.contains('ScanInputMode.rfid')) continue;
      if (!src.contains('ScanModeToggle')) offenders.add(path);
    }
    expect(offenders, isEmpty,
        reason: 'a screen that behaves differently in RFID mode must let the '
            'operator see and set which mode that is');
  });

  test('nobody hand-rolls their own copy of the toggle', () {
    final offenders = <String>[];
    for (final f in Directory('lib/screens').listSync().whereType<File>()) {
      final path = f.path.replaceAll('\\', '/');
      if (!path.endsWith('.dart')) continue;
      // The tell of a local reimplementation: flipping the mode by hand
      // instead of letting the shared toggle do it.
      if (f.readAsStringSync().contains('c.setScanInputMode(m)')) {
        offenders.add(path);
      }
    }
    expect(offenders, isEmpty,
        reason: 'use ScanModeToggle — three near-identical copies of this '
            'control is how they drifted apart in the first place');
  });

  test('the scan-only list is actually checking files that exist', () {
    for (final path in [...scanOnly, ...keepsAField.keys]) {
      expect(File(path).existsSync(), isTrue, reason: '$path was moved?');
    }
  });
}
