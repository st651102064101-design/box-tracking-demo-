import 'package:flutter_test/flutter_test.dart';
import 'package:smarttrace_pda/services/system_choice.dart';

void main() {
  test('Inventory is the only system without gates', () {
    expect(systemHasGates(inventorySystemId), isFalse);
    for (final id in ['gate1', 'gate2', 'gate3', 'rfidgate', 'full']) {
      expect(systemHasGates(id), isTrue, reason: '$id still has gates');
    }
  });
}
