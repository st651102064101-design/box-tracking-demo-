import 'dart:convert';

/// Gen2 memory banks as the native reader names them.
enum TagBank { epc, tid, user, reserved }

extension TagBankX on TagBank {
  String get wire => switch (this) {
        TagBank.epc => 'EPC',
        TagBank.tid => 'TID',
        TagBank.user => 'USER',
        TagBank.reserved => 'RESERVED',
      };

  String get label => switch (this) {
        TagBank.epc => 'EPC',
        TagBank.tid => 'TID',
        TagBank.user => 'User',
        TagBank.reserved => 'Reserved (รหัสผ่าน)',
      };

  /// TID is the chip's factory serial: unique per tag and locked by the
  /// maker. It is shown, never written.
  bool get writable => this != TagBank.tid;
}

/// Which password a Reserved write replaces. Each is two words.
enum TagPassword { kill, access }

extension TagPasswordX on TagPassword {
  /// Word offset inside the Reserved bank.
  int get offsetWords => this == TagPassword.kill ? 0 : 2;
  String get label => this == TagPassword.kill ? 'Kill password' : 'Access password';
}

class TagMemoryException implements Exception {
  final String message;
  const TagMemoryException(this.message);
  @override
  String toString() => message;
}

/// Pure conversions and checks for the read/write tag screen — no reader,
/// no Flutter, so every rule here is unit-tested.
class TagMemory {
  TagMemory._();

  static final _hexChars = RegExp(r'^[0-9A-F]*$');

  /// Upper-case HEX with spaces/dashes removed. Throws on anything else or
  /// on a half byte.
  static String normalizeHex(String input) {
    final hex = input.replaceAll(RegExp(r'[\s\-:]'), '').toUpperCase();
    if (!_hexChars.hasMatch(hex)) {
      throw const TagMemoryException('HEX ใช้ได้เฉพาะ 0–9 และ A–F');
    }
    if (hex.length.isOdd) {
      throw const TagMemoryException('HEX ต้องครบเป็นไบต์ (จำนวนตัวอักษรเป็นเลขคู่)');
    }
    return hex;
  }

  /// Gen2 writes whole 16-bit words: pad with 00 bytes to a multiple of 4.
  static String padToWords(String hex) {
    final rem = hex.length % 4;
    return rem == 0 ? hex : hex + '0' * (4 - rem);
  }

  /// UTF-8 bytes of [text] as HEX, padded to whole words.
  static String textToHex(String text) {
    final bytes = utf8.encode(text);
    final hex = bytes
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join()
        .toUpperCase();
    return padToWords(hex);
  }

  /// Best-effort readable text for a HEX value: trailing 00 padding is
  /// dropped and anything that is not printable ASCII shows as "·".
  static String hexToText(String hex) {
    var h = normalizeHex(hex);
    while (h.endsWith('00')) {
      h = h.substring(0, h.length - 2);
    }
    final out = StringBuffer();
    for (var i = 0; i + 1 < h.length; i += 2) {
      final b = int.parse(h.substring(i, i + 2), radix: 16);
      out.write(b >= 0x20 && b < 0x7F ? String.fromCharCode(b) : '·');
    }
    return out.toString();
  }

  /// Whether every byte decodes to printable ASCII (after trailing 00s), so
  /// the screen can default to Text for tags written that way.
  static bool looksLikeText(String hex) {
    if (hex.isEmpty) return false;
    final t = hexToText(hex);
    return t.isNotEmpty && !t.contains('·');
  }

  /// PC word with its EPC-length field (top five bits) set to [epcWords].
  static int pcWithLength(int pc, int epcWords) =>
      (pc & 0x07FF) | ((epcWords & 0x1F) << 11);

  /// HEX of the data to write, already validated for [bank].
  ///
  /// [asText] encodes [input] as UTF-8 first. EPC must be 1–31 words (the PC
  /// length field's range); a Reserved password is exactly 8 HEX digits.
  static String writeData(TagBank bank, String input, {required bool asText}) {
    if (!bank.writable) {
      throw const TagMemoryException('TID เป็นรหัสเฉพาะของชิป เขียนทับไม่ได้');
    }
    final raw = input.trim();
    if (raw.isEmpty) throw const TagMemoryException('กรอกข้อมูลที่จะเขียน');
    if (bank == TagBank.reserved) {
      final hex = normalizeHex(raw);
      if (hex.length != 8) {
        throw const TagMemoryException('รหัสผ่านต้องเป็น HEX 8 ตัว เช่น 00000000');
      }
      return hex;
    }
    final hex = asText ? epcTextToHex(raw) : padToWords(normalizeHex(raw));
    if (bank == TagBank.epc) {
      final words = hex.length ~/ 4;
      if (words < 1 || words > 31) {
        throw const TagMemoryException('EPC ยาวได้ 2–62 ไบต์');
      }
    }
    if (bank == TagBank.user && hex.length ~/ 4 > 512) {
      throw const TagMemoryException('ข้อมูล User ยาวเกินไป');
    }
    return hex;
  }

  /// Optional access password: empty means 0, otherwise 8 HEX digits.
  static String accessPassword(String input) {
    final raw = input.trim();
    if (raw.isEmpty) return '00000000';
    final hex = normalizeHex(raw);
    if (hex.length != 8) {
      throw const TagMemoryException('Access password ต้องเป็น HEX 8 ตัว');
    }
    return hex;
  }

  /// EPC width the box codes are written at: 96 bits, the same as the
  /// server's `encodeBarcodeToEpcHex`. The barcode sits right-aligned with
  /// zero bytes in front, so `box-009` reads back as `000000…626F782D303039`.
  static const epcTextBytes = 12;

  /// ASCII barcode as EPC HEX, left-padded with 00 bytes to [epcTextBytes].
  static String epcTextToHex(String text) {
    final bytes = utf8.encode(text);
    if (bytes.length > epcTextBytes) {
      throw TagMemoryException(
          'ข้อความยาว ${bytes.length} ไบต์ เกิน $epcTextBytes ไบต์ของ EPC 96 บิต');
    }
    final body = bytes
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join()
        .toUpperCase();
    return body.padLeft(epcTextBytes * 2, '0');
  }

  /// "E200 6811 …" — groups of four for reading on a small screen.
  static String grouped(String hex) {
    final b = StringBuffer();
    for (var i = 0; i < hex.length; i += 4) {
      if (i > 0) b.write(' ');
      b.write(hex.substring(i, i + 4 > hex.length ? hex.length : i + 4));
    }
    return b.toString();
  }
}
