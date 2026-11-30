import 'package:flutter_test/flutter_test.dart';
import 'package:smarttrace_pda/services/tag_memory.dart';

void main() {
  group('TagMemory conversions', () {
    test('text becomes UTF-8 HEX padded to whole words', () {
      expect(TagMemory.textToHex('BOX1'), '424F5831');
      expect(TagMemory.textToHex('ABC'), '41424300');
    });

    test('HEX back to text drops 00 padding and marks non-printables', () {
      expect(TagMemory.hexToText('41424300'), 'ABC');
      expect(TagMemory.hexToText('4101'), 'A·');
      expect(TagMemory.looksLikeText('424F5831'), isTrue);
      expect(TagMemory.looksLikeText('E2801160'), isFalse);
    });

    test('normalizeHex accepts spaces and lower case, rejects junk', () {
      expect(TagMemory.normalizeHex('e280 11-60'), 'E2801160');
      expect(() => TagMemory.normalizeHex('XYZ1'), throwsA(isA<TagMemoryException>()));
      expect(() => TagMemory.normalizeHex('ABC'), throwsA(isA<TagMemoryException>()));
    });

    test('PC length field holds the EPC word count', () {
      // 0x3000 = 6 words (96-bit EPC). Changing to 4 words keeps the low bits.
      expect(TagMemory.pcWithLength(0x3000, 4), 0x2000);
      expect(TagMemory.pcWithLength(0x3401, 8), 0x4401);
    });

    test('grouped splits into groups of four', () {
      expect(TagMemory.grouped('E2801160AB'), 'E280 1160 AB');
    });
  });

  group('TagMemory write rules', () {
    test('TID can never be written', () {
      expect(TagBank.tid.writable, isFalse);
      expect(() => TagMemory.writeData(TagBank.tid, 'E280', asText: false),
          throwsA(isA<TagMemoryException>()));
    });

    test('EPC, User and Reserved are writable', () {
      expect(TagBank.epc.writable, isTrue);
      expect(TagBank.user.writable, isTrue);
      expect(TagBank.reserved.writable, isTrue);
    });

    test('EPC text is right-aligned with zero bytes in front, 96 bits', () {
      expect(TagMemory.writeData(TagBank.epc, 'box-009', asText: true),
          '0000000000626F782D303039');
      expect(TagMemory.writeData(TagBank.epc, 'BOX-1', asText: true),
          '00000000000000424F582D31');
      expect(() => TagMemory.writeData(TagBank.epc, 'X' * 13, asText: true),
          throwsA(isA<TagMemoryException>()));
    });

    test('EPC HEX pads on the right to whole words', () {
      expect(TagMemory.writeData(TagBank.epc, 'e28011', asText: false), 'E2801100');
    });

    test('EPC length is limited to the PC field range', () {
      final tooLong = 'AB' * 64; // 64 bytes = 32 words
      expect(() => TagMemory.writeData(TagBank.epc, tooLong, asText: false),
          throwsA(isA<TagMemoryException>()));
      expect(() => TagMemory.writeData(TagBank.epc, '  ', asText: true),
          throwsA(isA<TagMemoryException>()));
    });

    test('a Reserved password is exactly 8 HEX digits', () {
      expect(TagMemory.writeData(TagBank.reserved, '1234abcd', asText: false), '1234ABCD');
      expect(() => TagMemory.writeData(TagBank.reserved, '1234', asText: false),
          throwsA(isA<TagMemoryException>()));
      expect(TagPassword.kill.offsetWords, 0);
      expect(TagPassword.access.offsetWords, 2);
    });

    test('access password defaults to zero and must be 8 HEX', () {
      expect(TagMemory.accessPassword(''), '00000000');
      expect(TagMemory.accessPassword('deadbeef'), 'DEADBEEF');
      expect(() => TagMemory.accessPassword('123'), throwsA(isA<TagMemoryException>()));
    });
  });
}
