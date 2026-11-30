import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../controllers/app_controller.dart';
import '../services/i18n.dart';
import '../services/rfid_service.dart';
import '../services/tag_memory.dart';
import '../theme.dart';
import '../widgets/common.dart';

/// "อ่าน/เขียนแท็ก" — pick any tag in range with the trigger, read every
/// memory bank, and write EPC, User or the Reserved passwords.
///
/// TID is read-only on purpose: it is the chip's factory serial, unique per
/// tag. Every write is read back before it is reported as done.
class TagReadWriteScreen extends StatefulWidget {
  const TagReadWriteScreen({super.key});

  @override
  State<TagReadWriteScreen> createState() => _TagReadWriteScreenState();
}

class _SeenTag {
  final String epc;
  int? rssi;
  int count;
  _SeenTag(this.epc, this.rssi) : count = 1;
}

class _BankValue {
  final String? hex;
  final String? error;

  /// The chip has no memory in this bank (every size overran).
  final bool none;
  const _BankValue({this.hex, this.error, this.none = false});
}

class _TagReadWriteScreenState extends State<TagReadWriteScreen> {
  late final AppController _c;
  StreamSubscription<List<RfidTagRead>>? _batchSub;
  StreamSubscription<bool>? _triggerSub;

  final Map<String, _SeenTag> _seen = {};
  bool _scanning = false;
  Timer? _scanTimer;

  String? _selected;
  bool _reading = false;
  int? _readMs;
  final Map<TagBank, _BankValue> _banks = {};

  TagBank _writeBank = TagBank.epc;
  TagPassword _password = TagPassword.access;
  bool _asText = true;
  bool _writing = false;
  bool _showAdvanced = false;
  final _dataCtrl = TextEditingController();
  final _accessCtrl = TextEditingController();
  String? _inputError;
  TagAccessResult? _lastWrite;
  String? _lastWriteSummary;

  @override
  void initState() {
    super.initState();
    _c = context.read<AppController>();
    _batchSub = _c.rfid.tagBatches.listen(_onBatch);
    _triggerSub = _c.rfid.triggers.listen((pressed) {
      if (!mounted) return;
      setState(() => _scanning = pressed);
    });
    _c.systemBackOverride = _back;
  }

  @override
  void dispose() {
    _batchSub?.cancel();
    _triggerSub?.cancel();
    if (_scanTimer != null) {
      _scanTimer!.cancel();
      _c.rfid.stopInventory();
    }
    if (identical(_c.systemBackOverride, _back)) _c.systemBackOverride = null;
    _dataCtrl.dispose();
    _accessCtrl.dispose();
    super.dispose();
  }

  void _back() {
    if (_selected != null) {
      setState(() {
        _selected = null;
        _banks.clear();
        _lastWrite = null;
      });
      return;
    }
    _c.goMoreHub();
  }

  void _onBatch(List<RfidTagRead> batch) {
    if (!mounted || _selected != null) return;
    var added = false;
    setState(() {
      for (final r in batch) {
        final epc = r.epc.toUpperCase();
        if (epc.isEmpty) continue;
        final t = _seen[epc];
        if (t == null) {
          _seen[epc] = _SeenTag(epc, r.rssi);
          added = true;
        } else {
          t.count++;
          if (r.rssi != null) t.rssi = r.rssi;
        }
      }
    });
    if (added) _c.rfid.playTone('ok');
  }

  /// On-screen alternative to the trigger: one short sweep.
  Future<void> _scanBriefly() async {
    if (_scanning) return;
    setState(() => _scanning = true);
    await _c.rfid.setAutoBeep(false);
    await _c.rfid.startInventory();
    _scanTimer = Timer(const Duration(seconds: 3), () async {
      _scanTimer = null;
      await _c.rfid.stopInventory();
      if (mounted) setState(() => _scanning = false);
    });
  }

  List<_SeenTag> get _sortedSeen {
    final list = _seen.values.toList();
    list.sort((a, b) => (b.rssi ?? -999).compareTo(a.rssi ?? -999));
    return list;
  }

  String get _password8 {
    try {
      return TagMemory.accessPassword(_accessCtrl.text);
    } on TagMemoryException {
      return '00000000';
    }
  }

  Future<void> _select(String epc) async {
    await _c.rfid.stopInventory();
    setState(() {
      _selected = epc;
      _banks.clear();
      _lastWrite = null;
      _inputError = null;
    });
    await _readAll();
  }

  /// Whole bank. Some chips (Impinj) reject a count-0 read with a memory
  /// overrun, so probe down through fixed sizes and keep the largest that
  /// reads. All sizes overrunning means the chip has no memory there.
  Future<_BankValue> _readWhole(String epc, TagBank bank, String pw) async {
    if (bank == TagBank.reserved) {
      return _asValue(
          await _c.rfid.readBank(epc, bank.wire, count: 4, password: pw));
    }
    final whole = await _c.rfid.readBank(epc, bank.wire, password: pw);
    if (whole.ok || !_overrun(whole)) return _asValue(whole);
    // One word first: a chip with no User memory is settled in one try.
    final one =
        await _c.rfid.readBank(epc, bank.wire, count: 1, password: pw);
    if (!one.ok) {
      return _overrun(one)
          ? const _BankValue(hex: '', none: true)
          : _asValue(one);
    }
    for (final words in const [32, 16, 8, 4, 2]) {
      final r = await _c.rfid
          .readBank(epc, bank.wire, count: words, password: pw);
      if (r.ok) return _asValue(r);
      if (!_overrun(r)) return _asValue(r);
    }
    return _asValue(one);
  }

  /// "Nothing at this size": chips either report a memory overrun or just
  /// stay silent for a range they do not have. Only used while probing,
  /// after the same tag has already answered other reads.
  static bool _overrun(TagAccessResult r) {
    final e = (r.error ?? '').toUpperCase();
    return e.contains('OVERRUN') || e.contains('NO_RESPONSE');
  }

  static _BankValue _asValue(TagAccessResult r) => r.ok
      ? _BankValue(hex: r.data ?? '')
      : _BankValue(
          error: (r.error ?? '').trim().isEmpty ? 'อ่านไม่สำเร็จ' : r.error);

  Future<void> _readAll() async {
    final epc = _selected;
    if (epc == null || _reading) return;
    setState(() {
      _reading = true;
      _readMs = null;
    });
    final watch = Stopwatch()..start();
    final pw = _password8;
    // One at a time: the reader runs a single access operation.
    // EPC is already known: it is how the tag was picked.
    for (final bank in const [TagBank.tid, TagBank.user, TagBank.reserved]) {
      final v = await _readWhole(epc, bank, pw);
      if (!mounted) return;
      setState(() => _banks[bank] = v);
    }
    if (!mounted) return;
    setState(() {
      _reading = false;
      _readMs = watch.elapsedMilliseconds;
    });
    _prefillInput();
  }

  /// Current value of the chosen write target, for editing in place.
  String? _currentValue() {
    switch (_writeBank) {
      case TagBank.epc:
        return _selected;
      case TagBank.user:
        return _banks[TagBank.user]?.hex;
      case TagBank.reserved:
        final hex = _banks[TagBank.reserved]?.hex;
        if (hex == null || hex.length < 16) return null;
        final o = _password.offsetWords * 4;
        return hex.substring(o, o + 8);
      case TagBank.tid:
        return null;
    }
  }

  void _prefillInput() {
    final v = _currentValue() ?? '';
    if (_writeBank == TagBank.reserved) {
      _asText = false;
    } else {
      _asText = v.isEmpty ? _asText : TagMemory.looksLikeText(v);
    }
    _dataCtrl.text = _asText && v.isNotEmpty ? TagMemory.hexToText(v) : v;
    _inputError = null;
  }

  void _chooseBank(TagBank bank) {
    if (bank == _writeBank) return;
    setState(() {
      _writeBank = bank;
      _lastWrite = null;
      _prefillInput();
    });
  }

  void _toggleFormat(bool asText) {
    if (asText == _asText) return;
    setState(() {
      // Convert what is in the box so switching never loses the value.
      try {
        if (asText) {
          final hex = TagMemory.normalizeHex(_dataCtrl.text);
          _dataCtrl.text = hex.isEmpty ? '' : TagMemory.hexToText(hex);
        } else {
          final text = _dataCtrl.text;
          _dataCtrl.text = text.isEmpty ? '' : TagMemory.textToHex(text);
        }
        _inputError = null;
      } on TagMemoryException catch (e) {
        _inputError = e.message;
      }
      _asText = asText;
    });
  }

  /// What to send for this write: word offset, data, and the EPC the tag will
  /// answer to afterwards. Throws [TagMemoryException] for bad input.
  Future<({int offset, String data, String verifyEpc, String summary})>
      _plan(String epc) async {
    final data = TagMemory.writeData(_writeBank, _dataCtrl.text,
        asText: _asText && _writeBank != TagBank.reserved);
    switch (_writeBank) {
      case TagBank.epc:
        final curWords = epc.length ~/ 4;
        final newWords = data.length ~/ 4;
        if (newWords == curWords) {
          return (
            offset: 2,
            data: data,
            verifyEpc: data,
            summary: 'EPC ${TagMemory.grouped(data)}'
          );
        }
        // A different length also changes the PC word's length field.
        final pcRead = await _c.rfid
            .readBank(epc, 'EPC', offset: 1, count: 1, password: _password8);
        if (!pcRead.ok || (pcRead.data ?? '').length != 4) {
          throw TagMemoryException(
              'อ่าน PC ของแท็กไม่ได้ จึงเปลี่ยนความยาว EPC ไม่ได้: ${pcRead.error ?? ''}');
        }
        final pc = TagMemory.pcWithLength(
            int.parse(pcRead.data!, radix: 16), newWords);
        final pcHex = pc.toRadixString(16).padLeft(4, '0').toUpperCase();
        return (
          offset: 1,
          data: pcHex + data,
          verifyEpc: data,
          summary: 'EPC ${TagMemory.grouped(data)} (ความยาวใหม่ $newWords เวิร์ด)'
        );
      case TagBank.user:
        if (_banks[TagBank.user]?.none == true) {
          throw const TagMemoryException('ชิปของแท็กนี้ไม่มีพื้นที่ User');
        }
        final size = _banks[TagBank.user]?.hex;
        if (size == null) {
          throw const TagMemoryException('อ่าน User ของแท็กนี้ไม่ได้ จึงเขียนไม่ได้');
        }
        if (size.isNotEmpty && data.length > size.length) {
          throw TagMemoryException(
              'ยาวเกินพื้นที่ User ของแท็กนี้ (${size.length ~/ 2} ไบต์)');
        }
        // Fill the rest with 00 so old text does not show through.
        final full = size.isEmpty ? data : data.padRight(size.length, '0');
        return (
          offset: 0,
          data: full,
          verifyEpc: epc,
          summary: 'User ${data.length ~/ 2} ไบต์'
        );
      case TagBank.reserved:
        return (
          offset: _password.offsetWords,
          data: data,
          verifyEpc: epc,
          summary: '${_password.label} ${TagMemory.grouped(data)}'
        );
      case TagBank.tid:
        throw const TagMemoryException('TID เป็นรหัสเฉพาะของชิป เขียนทับไม่ได้');
    }
  }

  Future<bool> _confirm(String summary) async {
    final warn = switch (_writeBank) {
      TagBank.epc =>
        'กล่องที่ผูกกับ EPC เดิมจะหาแท็กนี้ไม่เจอจนกว่าจะผูกใหม่',
      TagBank.reserved =>
        'ถ้าลืมรหัสผ่านนี้ แท็กที่ถูกล็อกจะอ่าน/เขียนไม่ได้อีก จดเก็บไว้ก่อน',
      _ => null,
    };
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('เขียนลงแท็ก?'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(summary,
                style: const TextStyle(
                    fontFamily: 'monospace', fontWeight: FontWeight.w700)),
            if (warn != null) ...[
              const SizedBox(height: 10),
              Text(warn, style: TextStyle(color: C.orange)),
            ],
          ],
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('ยกเลิก')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('เขียน')),
        ],
      ),
    );
    return ok == true;
  }

  Future<void> _write() async {
    final epc = _selected;
    if (epc == null || _writing) return;
    try {
      TagMemory.accessPassword(_accessCtrl.text);
    } on TagMemoryException catch (e) {
      setState(() => _inputError = e.message);
      return;
    }
    setState(() {
      _writing = true;
      _inputError = null;
      _lastWrite = null;
    });
    try {
      final plan = await _plan(epc);
      if (!mounted) return;
      if (!await _confirm(plan.summary)) return;
      final r = await _c.rfid.writeBank(epc, _writeBank.wire,
          offset: plan.offset,
          data: plan.data,
          password: _password8,
          verifyEpc: plan.verifyEpc);
      if (!mounted) return;
      setState(() {
        _lastWrite = r;
        _lastWriteSummary = plan.summary;
      });
      if (r.ok && r.verified) {
        HapticFeedback.mediumImpact();
        _c.rfid.playTone('ok');
        if (_writeBank == TagBank.epc) {
          // The tag now answers to its new EPC.
          _seen.remove(epc);
          _seen[plan.verifyEpc] = _SeenTag(plan.verifyEpc, null);
          setState(() => _selected = plan.verifyEpc);
        }
        await _readAll();
      } else {
        _c.rfid.playTone('error');
      }
    } on TagMemoryException catch (e) {
      if (mounted) setState(() => _inputError = e.message);
    } finally {
      if (mounted) setState(() => _writing = false);
    }
  }

  // ---------------------------------------------------------------- UI

  @override
  Widget build(BuildContext context) {
    final loc = context.watch<LocaleController>();
    final bottom = MediaQuery.of(context).padding.bottom;
    return AutoHideHeader(
        header: StickyHeader(
          onBack: _back,
          title: Text(loc.t('อ่าน/เขียนแท็ก')),
          subtitle: Text(_selected == null
              ? loc.t('เลือกแท็กที่จะอ่านหรือเขียน')
              : TagMemory.grouped(_selected!)),
        ),
        body: ListView(
          padding: EdgeInsets.fromLTRB(16, 14, 16, bottom + 24),
          children: _selected == null ? _pickView(loc) : _tagView(loc),
        ),
    );
  }

  List<Widget> _pickView(LocaleController loc) {
    final tags = _sortedSeen;
    return [
      Panel(
        color: C.heroBg,
        border: Border.all(color: C.heroBg),
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 22),
        child: Column(
          children: [
            Icon(_scanning ? Icons.wifi_tethering : Icons.nfc,
                color: C.lime, size: 40),
            const SizedBox(height: 10),
            Text(
              loc.t(_scanning ? 'กำลังค้นหาแท็ก…' : 'เหนี่ยวไกเพื่อค้นหาแท็ก'),
              textAlign: TextAlign.center,
              style: const TextStyle(
                  color: C.onHero, fontSize: 18, fontWeight: FontWeight.w800),
            ),
            const SizedBox(height: 4),
            Text(
              loc.t('ปล่อยไกแล้วแตะแท็กที่ต้องการ — แท็กที่ใกล้ที่สุดอยู่บนสุด'),
              textAlign: TextAlign.center,
              style: TextStyle(
                  color: C.onHero.withValues(alpha: 0.65), fontSize: 13),
            ),
            const SizedBox(height: 14),
            OutlinedButton.icon(
              onPressed: _scanning ? null : _scanBriefly,
              icon: Icon(Icons.sensors, color: C.onHero),
              label: Text(loc.t('ค้นหาแท็ก 3 วินาที'),
                  style: const TextStyle(color: C.onHero, fontWeight: FontWeight.w700)),
              style: OutlinedButton.styleFrom(
                minimumSize: const Size.fromHeight(46),
                side: BorderSide(color: C.onHero.withValues(alpha: 0.35)),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
              ),
            ),
          ],
        ),
      ),
      const SizedBox(height: 16),
      Row(
        children: [
          Caption(loc.t('แท็กที่พบ (${tags.length})')),
          const Spacer(),
          if (tags.isNotEmpty)
            TextButton(
              onPressed: () => setState(_seen.clear),
              child: Text(loc.t('ล้างรายการ')),
            ),
        ],
      ),
      const SizedBox(height: 6),
      if (tags.isEmpty)
        Panel(
          child: Text(loc.t('ยังไม่พบแท็ก'),
              textAlign: TextAlign.center, style: TextStyle(color: C.muted)),
        ),
      for (final t in tags) ...[
        _tagRow(t),
        const SizedBox(height: 8),
      ],
    ];
  }

  Widget _tagRow(_SeenTag t) {
    final text = TagMemory.looksLikeText(t.epc) ? TagMemory.hexToText(t.epc) : null;
    return Material(
      color: C.surface,
      borderRadius: BorderRadius.circular(16),
      child: InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: _scanning ? null : () => _select(t.epc),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: C.border)),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(TagMemory.grouped(t.epc),
                        style: const TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 13.5,
                            fontWeight: FontWeight.w700)),
                    if (text != null)
                      Text(text,
                          style: TextStyle(fontSize: 12.5, color: C.muted)),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  if (t.rssi != null)
                    Pill('${t.rssi} dBm', color: C.limeText, bg: C.limeBg),
                  const SizedBox(height: 4),
                  Text('×${t.count}',
                      style: TextStyle(fontSize: 11.5, color: C.muted)),
                ],
              ),
              Icon(Icons.chevron_right, color: C.chevron),
            ],
          ),
        ),
      ),
    );
  }

  List<Widget> _tagView(LocaleController loc) {
    return [
      Row(
        children: [
          Caption(loc.t('ข้อมูลในแท็ก')),
          if (_readMs != null) ...[
            const SizedBox(width: 8),
            Pill('$_readMs ms', color: C.limeText, bg: C.limeBg),
          ],
          const Spacer(),
          TextButton.icon(
            onPressed: _reading || _writing ? null : _readAll,
            icon: _reading
                ? const SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.refresh, size: 18),
            label: Text(loc.t('อ่านใหม่')),
          ),
        ],
      ),
      const SizedBox(height: 6),
      Panel(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
        child: Column(
          children: [
            _bankRow(loc, TagBank.epc, _selected),
            Divider(height: 1, color: C.border),
            _bankRow(loc, TagBank.tid, _banks[TagBank.tid]?.hex,
                error: _banks[TagBank.tid]?.error),
            Divider(height: 1, color: C.border),
            _bankRow(loc, TagBank.user, _banks[TagBank.user]?.hex,
                error: _banks[TagBank.user]?.error,
                none: _banks[TagBank.user]?.none == true),
            Divider(height: 1, color: C.border),
            _bankRow(loc, TagBank.reserved, _banks[TagBank.reserved]?.hex,
                error: _banks[TagBank.reserved]?.error),
          ],
        ),
      ),
      const SizedBox(height: 18),
      Caption(loc.t('เขียนลงแท็ก')),
      const SizedBox(height: 8),
      _writePanel(loc),
      if (_lastWrite != null) ...[
        const SizedBox(height: 12),
        _resultPanel(loc, _lastWrite!),
      ],
    ];
  }

  Widget _bankRow(LocaleController loc, TagBank bank, String? hex,
      {String? error, bool none = false}) {
    final waiting = hex == null && error == null && _reading;
    Widget value;
    if (waiting) {
      value = Text(loc.t('กำลังอ่าน…'), style: TextStyle(color: C.muted));
    } else if (error != null) {
      value = Text(error, style: TextStyle(color: C.red, fontSize: 12.5));
    } else if (none) {
      value = Text(loc.t('ชิปนี้ไม่มีพื้นที่ User'),
          style: TextStyle(color: C.muted));
    } else if (hex == null || hex.isEmpty) {
      value = Text(loc.t('ไม่มีข้อมูล'), style: TextStyle(color: C.muted));
    } else {
      final shown = bank == TagBank.reserved && hex.length >= 16
          ? 'Kill ${TagMemory.grouped(hex.substring(0, 8))}\n'
              'Access ${TagMemory.grouped(hex.substring(8, 16))}'
          : TagMemory.grouped(hex);
      final text =
          bank != TagBank.reserved && bank != TagBank.tid && TagMemory.looksLikeText(hex)
              ? TagMemory.hexToText(hex)
              : null;
      value = Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SelectableText(shown,
              style: const TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 13,
                  fontWeight: FontWeight.w600)),
          if (text != null)
            Text('“$text”', style: TextStyle(fontSize: 12.5, color: C.muted)),
        ],
      );
    }
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 82,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(bank == TagBank.reserved ? 'Reserved' : bank.label,
                    style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w800,
                        color: C.ink2)),
                const SizedBox(height: 3),
                if (!bank.writable)
                  Row(children: [
                    Icon(Icons.lock_outline, size: 12, color: C.muted),
                    const SizedBox(width: 2),
                    Text(loc.t('แก้ไม่ได้'),
                        style: TextStyle(fontSize: 11, color: C.muted)),
                  ]),
              ],
            ),
          ),
          Expanded(child: value),
        ],
      ),
    );
  }

  Widget _segment<T>(
      {required List<(T, String)> options,
      required T value,
      required ValueChanged<T> onChanged}) {
    return Container(
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
          color: C.neutralBg, borderRadius: BorderRadius.circular(12)),
      child: Row(
        children: [
          for (final o in options)
            Expanded(
              child: GestureDetector(
                onTap: _writing ? null : () => onChanged(o.$1),
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 150),
                  padding: const EdgeInsets.symmetric(vertical: 9),
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: o.$1 == value ? C.surface : Colors.transparent,
                    borderRadius: BorderRadius.circular(9),
                    border: o.$1 == value ? Border.all(color: C.border) : null,
                  ),
                  child: Text(o.$2,
                      style: TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w700,
                          color: o.$1 == value ? C.ink : C.muted)),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _writePanel(LocaleController loc) {
    final reserved = _writeBank == TagBank.reserved;
    final hint = switch (_writeBank) {
      TagBank.epc => _asText ? 'เช่น BOX-0001' : 'เช่น E2001234ABCD',
      TagBank.user => _asText ? 'ข้อความที่จะเก็บในแท็ก' : 'HEX เช่น 48454C4C4F',
      _ => '8 ตัว เช่น 12345678',
    };
    return Panel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          FieldLabel(loc.t('ส่วนที่จะเขียน')),
          _segment<TagBank>(
            options: const [
              (TagBank.epc, 'EPC'),
              (TagBank.user, 'User'),
              (TagBank.reserved, 'รหัสผ่าน'),
            ],
            value: _writeBank,
            onChanged: _chooseBank,
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              Icon(Icons.lock_outline, size: 14, color: C.muted),
              const SizedBox(width: 4),
              Expanded(
                child: Text(
                  loc.t('TID เป็นรหัสเฉพาะของชิป เขียนทับไม่ได้'),
                  style: TextStyle(fontSize: 12, color: C.muted),
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
          if (reserved) ...[
            FieldLabel(loc.t('รหัสผ่านที่จะเปลี่ยน')),
            _segment<TagPassword>(
              options: const [
                (TagPassword.access, 'Access'),
                (TagPassword.kill, 'Kill'),
              ],
              value: _password,
              onChanged: (p) => setState(() {
                _password = p;
                _prefillInput();
              }),
            ),
            const SizedBox(height: 14),
          ] else ...[
            FieldLabel(loc.t('รูปแบบข้อมูล')),
            _segment<bool>(
              options: const [(true, 'ข้อความ'), (false, 'HEX')],
              value: _asText,
              onChanged: _toggleFormat,
            ),
            const SizedBox(height: 14),
          ],
          FieldLabel(loc.t(reserved ? 'รหัสผ่านใหม่ (HEX)' : 'ข้อมูลใหม่')),
          TextField(
            controller: _dataCtrl,
            enabled: !_writing,
            maxLines: _writeBank == TagBank.user ? 3 : 1,
            minLines: 1,
            textCapitalization: _asText && !reserved
                ? TextCapitalization.none
                : TextCapitalization.characters,
            style: const TextStyle(fontFamily: 'monospace', fontSize: 15),
            decoration: pdaInput(loc.t(hint)).copyWith(errorText: _inputError),
            // Rebuild on every keystroke so the byte preview follows the box.
            onChanged: (_) => setState(() => _inputError = null),
          ),
          const SizedBox(height: 6),
          Text(_preview(loc),
              style: TextStyle(fontSize: 12, color: C.muted)),
          const SizedBox(height: 10),
          InkWell(
            onTap: () => setState(() => _showAdvanced = !_showAdvanced),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Row(
                children: [
                  Icon(_showAdvanced ? Icons.expand_less : Icons.expand_more,
                      size: 18, color: C.muted),
                  const SizedBox(width: 4),
                  Text(loc.t('แท็กมีรหัสผ่าน (Access password)'),
                      style: TextStyle(fontSize: 13, color: C.ink2)),
                ],
              ),
            ),
          ),
          if (_showAdvanced) ...[
            TextField(
              controller: _accessCtrl,
              enabled: !_writing,
              textCapitalization: TextCapitalization.characters,
              style: const TextStyle(fontFamily: 'monospace'),
              decoration: pdaInput(loc.t('ว่างไว้ = 00000000')),
            ),
            const SizedBox(height: 4),
            Text(loc.t('ใช้กับแท็กที่ถูกล็อกไว้ด้วยรหัสผ่านเท่านั้น'),
                style: TextStyle(fontSize: 12, color: C.muted)),
          ],
          const SizedBox(height: 14),
          PrimaryButton(
            label: loc.t(_writing ? 'กำลังเขียน…' : 'เขียนลงแท็ก'),
            icon: Icons.edit,
            onTap: _writing || _reading ? null : _write,
          ),
        ],
      ),
    );
  }

  String _preview(LocaleController loc) {
    try {
      final hex = TagMemory.writeData(_writeBank, _dataCtrl.text,
          asText: _asText && _writeBank != TagBank.reserved);
      return '${loc.t('จะเขียน')} ${hex.length ~/ 2} ${loc.t('ไบต์')}: ${TagMemory.grouped(hex)}';
    } on TagMemoryException {
      return loc.t('ข้อมูลจะถูกเติม 00 ให้ครบเวิร์ด (2 ไบต์) อัตโนมัติ');
    }
  }

  Widget _resultPanel(LocaleController loc, TagAccessResult r) {
    final good = r.ok && r.verified;
    final color = good ? C.limeText : (r.ok ? C.orange : C.red);
    final bg = good ? C.limeBg : (r.ok ? C.orangeBg : C.redBg);
    final border = good ? C.limeBorder : (r.ok ? C.orangeBorder : C.redBorder);
    final title = good
        ? loc.t('เขียนสำเร็จ และอ่านกลับตรงกัน')
        : r.ok
            ? loc.t('เขียนแล้ว แต่อ่านกลับไม่ตรง — ตรวจแท็กก่อนเขียนซ้ำ')
            : loc.t('เขียนไม่สำเร็จ');
    return Panel(
      color: bg,
      border: Border.all(color: border),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(good ? Icons.check_circle : Icons.error_outline, color: color),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title,
                    style: TextStyle(
                        color: color, fontWeight: FontWeight.w800, fontSize: 14.5)),
                if (_lastWriteSummary != null)
                  Text(_lastWriteSummary!,
                      style: const TextStyle(fontFamily: 'monospace', fontSize: 12.5)),
                if (r.ms != null)
                  Text('${r.ms} ms', style: TextStyle(fontSize: 12, color: C.muted)),
                if (r.error != null)
                  Text(r.error!, style: TextStyle(fontSize: 12.5, color: C.red)),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
