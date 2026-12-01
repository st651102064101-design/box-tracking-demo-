import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../controllers/app_controller.dart';
import '../services/api_client.dart';
import '../services/i18n.dart';
import '../theme.dart';
import '../widgets/common.dart';
import '../widgets/scan_capture.dart';
import '../widgets/scan_prompt_card.dart';

/// "รับเข้า" — new goods only. Barcodes the system has never seen are
/// registered as the chosen box type and taken in at the same time; they land
/// in the warehouse waiting for putaway. A box coming back from a customer
/// belongs to "รับคืน" and the server refuses it here.
class ReceiveScreen extends StatefulWidget {
  const ReceiveScreen({super.key});
  @override
  State<ReceiveScreen> createState() => _ReceiveScreenState();
}

class _ReceiveScreenState extends State<ReceiveScreen> {
  // Read in initState: dispose may no longer look anything up in context.
  late final AppController _c;
  final _supplier = TextEditingController();
  final _supplierFocus = FocusNode();
  String? _type;
  bool _saving = false;
  /// The new-type dialog is open: the scanner must not type into it.
  bool _addingType = false;

  /// Types created here, shown before the next state refresh brings them.
  final Map<String, String> _added = {};
  String? _error;

  @override
  void initState() {
    super.initState();
    _c = context.read<AppController>();
    // The scan capture takes focus back whenever it is lost; park it while
    // the supplier name is being typed.
    _supplierFocus.addListener(() {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _supplier.dispose();
    _supplierFocus.dispose();
    _c.rfid.stopInventory();
    super.dispose();
  }

  List<MapEntry<String, String>> _types(AppController c) {
    final all = <String, String>{
      ..._added,
      for (final id in c.S?.boxtypes.keys ?? const <String>[])
        id: c.S!.typeName(id),
    };
    return all.entries.toList()..sort((a, b) => a.key.compareTo(b.key));
  }

  Future<void> _newType() async {
    setState(() => _addingType = true);
    final created = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (_) => _NewTypeDialog(controller: _c),
    );
    if (!mounted) return;
    setState(() {
      _addingType = false;
      if (created != null) {
        _type = created['id'].toString();
        _added[_type!] = '${created['name']}';
        _error = null;
      }
    });
    if (created != null) unawaited(_c.refresh());
  }

  Future<void> _submit() async {
    final c = _c;
    final tags = List<String>.from(c.receiveCodes);
    final items = [
      for (final epc in c.receiveTagsByStrength)
        {'epc': epc, if (c.receiveTagNames[epc] != null) 'code': c.receiveTagNames[epc]!},
    ];
    if ((tags.isEmpty && items.isEmpty) || _saving) return;
    final types = _types(c);
    final type = _type ?? (types.length == 1 ? types.single.key : null);
    if (type == null &&
        (items.isNotEmpty || tags.any((t) => c.S?.box(t) == null))) {
      setState(() => _error = 'เลือกประเภทกล่องก่อน');
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final r = await c.api.gateReceive(
        tags: tags,
        items: items,
        gate: int.tryParse(c.gate) ?? 0,
        boxType: type,
        supplier: _supplier.text.trim(),
        employeeId: c.emp?.id,
        recorder: c.emp?.name,
      );
      final rejected = (r['rejected'] as List?)?.join(', ') ?? '';
      final named = ((r['bound'] as List?) ?? const [])
          .map((b) => (b as Map)['tag'])
          .join(', ');
      c.toastMsg(
          'รับเข้าแล้ว',
          '${r['count']} กล่อง · รอจัดเก็บ'
              '${named.isEmpty ? '' : ' · $named'}'
              '${rejected.isEmpty ? '' : ' · ไม่รับ: $rejected'}',
          rejected.isEmpty ? ResultKind.ok : ResultKind.warn);
      c.clearReceiveCodes();
      unawaited(c.refresh());
    } catch (e) {
      // No connection: keep the batch in the outbox so it is sent later instead
      // of being lost. A refusal from the server is shown, not queued.
      if (e is ApiException) {
        if (mounted) setState(() => _error = e.message);
      } else {
        c.queueReceive(
          tags: tags,
          items: items.map((i) => {'epc': '${i['epc']}', if (i['code'] != null) 'code': '${i['code']}'}).toList(),
          gate: int.tryParse(c.gate) ?? 0,
          boxType: type,
          supplier: _supplier.text.trim(),
        );
        c.clearReceiveCodes();
        c.toastMsg('บันทึกออฟไลน์', 'รอ sync · ${tags.length + items.length} กล่อง',
            ResultKind.info);
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  /// One unbound tag: its signal, the name it will get, pair and remove.
  Widget _tagRow(AppController c, LocaleController loc, String epc) {
    final name = c.receiveTagNames[epc];
    final waiting = c.receivePairEpc == epc;
    final tail = epc.length > 8 ? epc.substring(epc.length - 8) : epc;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Panel(
        padding: const EdgeInsets.fromLTRB(14, 6, 6, 6),
        radius: 14,
        color: waiting ? C.limeBg : null,
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(name ?? loc.t('ตั้งชื่ออัตโนมัติ'),
                      style: const TextStyle(
                          fontSize: 15, fontWeight: FontWeight.w700)),
                  Text(
                      waiting
                          ? loc.t('ยิงบาร์โค้ดของกล่องนี้')
                          : '…$tail · ${c.receiveTags[epc]} dBm',
                      style: TextStyle(
                          fontSize: 12,
                          color: waiting ? C.limeDeep : C.muted,
                          fontFamily: waiting ? null : 'monospace')),
                ],
              ),
            ),
            TextButton(
              onPressed: _saving
                  ? null
                  : () => c.startPairing(waiting ? null : epc),
              child: Text(loc.t(waiting ? 'ยกเลิก' : 'ยิงบาร์โค้ด')),
            ),
            IconButton(
              icon: Icon(Icons.close, color: C.faint),
              onPressed: () {
                if (waiting) c.startPairing(null);
                c.removeReceiveTag(epc);
              },
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.watch<AppController>();
    final loc = context.watch<LocaleController>();
    final bottom = MediaQuery.of(context).padding.bottom;
    final isRfid = c.scanInputMode == ScanInputMode.rfid;
    final codes = c.receiveCodes;
    final types = _types(c);
    final chosen = _type ?? (types.length == 1 ? types.single.key : null);

    final pairing = c.receivePairEpc;
    final total = codes.length + c.receiveTags.length;

    return ScanCapture(
      enabled: (!isRfid || pairing != null) &&
          !_supplierFocus.hasFocus &&
          !_saving &&
          !_addingType,
      onScan: (raw) => c.receivePairEpc != null
          ? c.pairReceiveTag(raw)
          : c.addReceiveCode(raw),
      child: AutoHideHeader(
        header: StickyHeader(
          onBack: c.backToHome,
          title: Text(loc.t('รับเข้า')),
          subtitle: Text(loc.t('ของใหม่เข้าคลัง')),
        ),
        body: Column(
          children: [
            Expanded(
              child: ListView(
                padding: EdgeInsets.fromLTRB(16, 15, 16, bottom + 20),
                children: [
                  if (c.hasIntegratedRfid) ...[
                    ScanModeToggle(onChanged: (_) {}),
                    const SizedBox(height: 12),
                  ],
                  Caption(loc.t('ประเภทกล่อง (สำหรับบาร์โค้ดใหม่)')),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      for (final t in types)
                        ChoiceChip(
                          label: Text(t.value),
                          selected: chosen == t.key,
                          onSelected: (_) => setState(() {
                            _type = t.key;
                            _error = null;
                          }),
                        ),
                      ActionChip(
                        avatar: const Icon(Icons.add, size: 18),
                        label: Text(loc.t('ประเภทใหม่')),
                        onPressed: _saving ? null : _newType,
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: _supplier,
                    focusNode: _supplierFocus,
                    onTapOutside: (_) => _supplierFocus.unfocus(),
                    decoration: pdaInput(loc.t('ซัพพลายเออร์ (ถ้ามี)'),
                        radius: 14),
                  ),
                  const SizedBox(height: 14),
                  ScanPromptCard(
                    icon: isRfid ? Icons.wifi_tethering : Icons.qr_code_2,
                    title: loc.t(isRfid
                        ? 'เหนี่ยวไกเพื่ออ่านแท็ก RFID'
                        : 'กดปุ่ม SCANNER ที่เครื่อง'),
                    subtitle: loc.t('ยิงกล่องที่รับเข้าทีละใบ'),
                    busy: _saving,
                  ),
                  if (_error != null) ...[
                    const SizedBox(height: 10),
                    Text(_error!,
                        style: TextStyle(
                            fontSize: 13,
                            color: C.red,
                            fontWeight: FontWeight.w700)),
                  ],
                  const SizedBox(height: 12),
                  if (c.receiveTags.isNotEmpty) ...[
                    Caption(
                        '${loc.t('แท็กใหม่')} ${c.receiveTags.length} · ${loc.t('ใกล้สุดอยู่บน')}'),
                    const SizedBox(height: 4),
                    Text(loc.t('ไม่ยิงบาร์โค้ด ระบบจะตั้งชื่อให้ตามลำดับ'),
                        style: TextStyle(fontSize: 12, color: C.muted)),
                    const SizedBox(height: 8),
                    for (final epc in c.receiveTagsByStrength)
                      _tagRow(c, loc, epc),
                  ],
                  for (final code in codes.reversed)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: Panel(
                        padding: const EdgeInsets.fromLTRB(14, 6, 6, 6),
                        radius: 14,
                        child: Row(
                          children: [
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Text(code,
                                      style: const TextStyle(
                                          fontSize: 15,
                                          fontWeight: FontWeight.w700,
                                          fontFamily: 'monospace')),
                                  Text(
                                      loc.t(c.S?.box(code) == null
                                          ? 'กล่องใหม่ · จะลงทะเบียนให้'
                                          : 'มีในระบบแล้ว'),
                                      style: TextStyle(
                                          fontSize: 12, color: C.muted)),
                                ],
                              ),
                            ),
                            IconButton(
                              icon: Icon(Icons.close, color: C.faint),
                              onPressed: () => c.removeReceiveCode(code),
                            ),
                          ],
                        ),
                      ),
                    ),
                ],
              ),
            ),
            if (total > 0)
              Padding(
                padding: EdgeInsets.fromLTRB(16, 0, 16, 0),
                child: Align(
                  alignment: Alignment.centerRight,
                  child: TextButton(
                    onPressed: _saving
                        ? null
                        : () {
                            c.clearReceiveCodes();
                            setState(() => _error = null);
                          },
                    child: Text(loc.t('ล้างรายการ')),
                  ),
                ),
              ),
            if (total > 0)
              Padding(
                padding: EdgeInsets.fromLTRB(16, 8, 16, bottom + 12),
                child: SizedBox(
                  width: double.infinity,
                  child: FilledButton(
                    onPressed: _saving ? null : _submit,
                    style: FilledButton.styleFrom(
                      backgroundColor: C.ink,
                      padding: const EdgeInsets.symmetric(vertical: 14),
                      shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12)),
                    ),
                    child: Text(_saving
                        ? loc.t('กำลังบันทึก…')
                        : '${loc.t('ยืนยันรับเข้า')} ($total)'),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// Name (and optionally size) of a box type that is not on file yet.
class _NewTypeDialog extends StatefulWidget {
  final AppController controller;
  const _NewTypeDialog({required this.controller});
  @override
  State<_NewTypeDialog> createState() => _NewTypeDialogState();
}

class _NewTypeDialogState extends State<_NewTypeDialog> {
  final _name = TextEditingController();
  final _dim = TextEditingController();
  bool _saving = false;
  String? _error;

  @override
  void dispose() {
    _name.dispose();
    _dim.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final name = _name.text.trim();
    if (name.isEmpty) {
      setState(() => _error = 'กรอกชื่อประเภท');
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    final c = widget.controller;
    try {
      final type =
          await c.api.createBoxType(name: name, dim: _dim.text.trim());
      if (mounted) Navigator.pop(context, type);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = e is ApiException ? e.message : c.errorMessage(e);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final loc = context.watch<LocaleController>();
    return AlertDialog(
      title: Text(loc.t('ประเภทกล่องใหม่')),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              controller: _name,
              decoration: InputDecoration(labelText: loc.t('ชื่อประเภท')),
            ),
            TextField(
              controller: _dim,
              decoration: InputDecoration(
                  labelText: loc.t('ขนาด ซม. (ถ้ามี)'), hintText: '60x40x32'),
            ),
            if (_error != null) ...[
              const SizedBox(height: 10),
              Text(_error!, style: TextStyle(fontSize: 13, color: C.red)),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
            onPressed: _saving ? null : () => Navigator.pop(context),
            child: Text(loc.t('ยกเลิก'))),
        FilledButton(
            onPressed: _saving ? null : _save,
            child: Text(loc.t('บันทึกประเภท'))),
      ],
    );
  }
}
