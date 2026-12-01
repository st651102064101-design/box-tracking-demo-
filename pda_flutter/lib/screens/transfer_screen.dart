import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../controllers/app_controller.dart';
import '../models/box.dart';
import '../services/api_client.dart';
import '../services/i18n.dart';
import '../theme.dart';
import '../widgets/common.dart';
import '../widgets/scan_capture.dart';

/// "ย้ายตำแหน่ง" — relocate boxes already sitting in the warehouse to a new
/// zone/rack/shelf/slot. Reuses [AppController.putawayBox] (the same call
/// BoxRegisterScreen's putaway step makes) rather than a dedicated transfer
/// endpoint — the backend already logs a 'relocate' history entry instead of
/// 'putaway' whenever the box's status is already 'warehouse'.
///
/// Two ways to pick what's moving:
///  - บาร์โค้ด: one box at a time, either scanned/typed or chosen from a
///    searchable list, into one zone/rack/shelf/slot.
///  - RFID: sweep a pile at once — every distinct tag the trigger finds
///    (that's actually 'warehouse' status) joins a batch list. The batch
///    shares one zone + rack (the common case: moving a shelf's worth of
///    boxes to the same rack), but each box keeps its own shelf/slot picker,
///    since "same rack, different shelf/slot each" is exactly the case this
///    mode exists for.
class TransferScreen extends StatefulWidget {
  /// Putaway: only boxes still waiting for a shelf can be picked.
  final bool putaway;
  const TransferScreen({super.key, this.putaway = false});
  @override
  State<TransferScreen> createState() => _TransferScreenState();
}

class _TransferScreenState extends State<TransferScreen> {
  // ── barcode mode: single target ──────────────────────────────────────
  Box? _target;
  String? _error;
  bool _saving = false;

  /// false = scan/type a code; true = browse a searchable list of boxes
  /// instead. Toggled by a small link above the input, not a full segmented
  /// control — this is the exception path (no scanner handy, or the code is
  /// worn off), not a coin-flip choice made every time.
  bool _pickFromList = false;
  final _listSearchCtrl = TextEditingController();

  /// The destination, and the only way it can ever be set: scanned off the
  /// shelf's own barcode (see [LocationScanField]). Null until then, which is
  /// what keeps the confirm button disabled.
  Map<String, String>? _dest;

  // ── RFID mode: bulk select ────────────────────────────────────────────
  StreamSubscription<bool>? _triggerSub;
  bool _reading = false;
  final Set<String> _excluded = {}; // tags unchecked out of the sweep result
  bool _bulkSaving = false;
  int _bulkDone = 0;
  String? _bulkError;

  /// One scanned destination for the whole sweep. Per-box shelf/slot pickers
  /// used to live here, but they were pickers — the thing this screen no
  /// longer has. A batch going to different shelves is now several sweeps,
  /// one per shelf, which is also what actually happens physically.
  Map<String, String>? _bulkDest;

  // Kept from initState: dispose may no longer look anything up in context.
  late final AppController _c = context.read<AppController>();

  String get _scanPrompt => widget.putaway
      ? 'ยิงบาร์โค้ดกล่องที่จะจัดเก็บ'
      : 'ยิงบาร์โค้ดกล่องที่จะย้าย';

  String get _doneTitle =>
      widget.putaway ? 'จัดเก็บเข้าชั้นแล้ว' : 'ย้ายตำแหน่งแล้ว';

  /// Boxes this screen can move: everything shelved in this warehouse, or for
  /// putaway, everything still waiting (including ones with no warehouse yet).
  List<Box> _candidates(AppController c) {
    final boxes = c.S?.boxes ?? const <Box>[];
    if (widget.putaway) {
      return boxes
          .where((b) =>
              b.awaitingPutaway &&
              (b.currentWh.isEmpty || b.currentWh == c.wh))
          .toList();
    }
    return boxes
        .where((b) => b.status == 'warehouse' && b.location['wh'] == c.wh)
        .toList();
  }

  @override
  void initState() {
    super.initState();
    _triggerSub = _c.rfid.triggers.listen((pressed) {
      if (mounted) setState(() => _reading = pressed);
    });
  }

  @override
  void dispose() {
    _listSearchCtrl.dispose();
    _triggerSub?.cancel();
    // Leaving mid-sweep must not leave the antenna running in the
    // background, and a stale batch from this visit has no business
    // surviving into the next one.
    _c.rfid.stopInventory();
    _c.transferRfidHits.clear();
    _c.shelfStep = false;
    if (identical(_c.systemBackOverride, _backToSweep)) {
      _c.systemBackOverride = null;
    }
    super.dispose();
  }

  /// Side effects of a mode switch. The mode itself is already set by
  /// [ScanModeToggle] before this runs — a half-built batch from the other
  /// mode has no meaning in this one, so it is dropped rather than carried.
  void _setMode(AppController c, ScanInputMode m) {
    c.transferRfidHits.clear();
    _excluded.clear();
    _bulkDest = null;
    _bulkError = null;
    setState(() {});
  }

  void _backToSweep() => _c.setShelfStep(false);

  void _openShelfStep() {
    setState(() {
      _bulkDest = null;
      _bulkError = null;
    });
    _c.setShelfStep(true);
  }

  // ── barcode: single target ────────────────────────────────────────────
  /// The box to move, straight off the imager. No typed path: this screen
  /// rewrites where a box is, and a mistyped tag moves a box that nobody
  /// touched. Picking one off the list (the other branch of this step) stays
  /// available for a box that can't be scanned.
  void _resolve(String raw) {
    final c = _c;
    final tag = c.resolveTag(raw);
    final b = c.S?.box(tag);
    if (b == null) {
      setState(() => _error = 'ไม่พบกล่อง "$raw" ในระบบ');
      return;
    }
    if (b.status != 'warehouse') {
      setState(() => _error =
          'ย้ายตำแหน่งได้เฉพาะกล่องที่อยู่ในคลังเท่านั้น (สถานะปัจจุบัน: ${StatusMeta.of(b.status).label})');
      return;
    }
    if (widget.putaway && !b.awaitingPutaway) {
      setState(() => _error = 'กล่องนี้อยู่บนชั้นแล้ว — ใช้เมนูย้ายตำแหน่ง');
      return;
    }
    setState(() {
      _target = b;
      _error = null;
      _pickFromList = false;
      _dest = null;
    });
  }

  void _changeTarget() {
    setState(() {
      _target = null;
      _error = null;
      _pickFromList = false;
      _listSearchCtrl.clear();
      _dest = null;
    });
  }

  Future<void> _submitSingle() async {
    final c = _c;
    final b = _target;
    if (b == null || _dest == null || _saving) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final d = _dest!;
      await c.putawayBox(b.tag, d);
      if (!mounted) return;
      c.toastMsg(_doneTitle, b.tag, ResultKind.ok);
      await c.refresh();
      if (!mounted) return;
      _changeTarget();
    } catch (e) {
      setState(
          () => _error = e is ApiException ? e.message : c.errorMessage(e));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  // ── RFID: bulk transfer ────────────────────────────────────────────────
  Future<void> _submitBulk() async {
    final c = _c;
    final tags =
        c.transferRfidHits.where((t) => !_excluded.contains(t)).toList();
    if (tags.isEmpty || _bulkDest == null || _bulkSaving) return;
    setState(() {
      _bulkSaving = true;
      _bulkDone = 0;
      _bulkError = null;
    });
    final failed = <String>[];
    for (final tag in tags) {
      try {
        await c.putawayBox(tag, _bulkDest!);
        if (mounted) setState(() => _bulkDone++);
      } catch (_) {
        failed.add(tag);
      }
    }
    if (!mounted) return;
    if (failed.isEmpty) {
      c.toastMsg(_doneTitle, '${tags.length} กล่อง', ResultKind.ok);
      unawaited(c.refresh());
      setState(() {
        c.transferRfidHits.clear();
        _excluded.clear();
        _bulkDest = null;
        _bulkSaving = false;
      });
      c.setShelfStep(false);
    } else {
      setState(() {
        _bulkError =
            'ย้ายไม่สำเร็จ ${failed.length}/${tags.length} กล่อง: ${failed.join(', ')}';
        _bulkSaving = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.watch<AppController>();
    final loc = context.watch<LocaleController>();
    final bottom = MediaQuery.of(context).padding.bottom;
    // Where the operator is in the three steps, so the next one is never a guess.
    final step = widget.putaway
        ? (_target == null && _bulkDest == null && !c.shelfStep
            ? 1
            : (c.shelfStep || _target != null && _dest == null) ? 2 : 3)
        : null;
    final stepHint = step == null
        ? null
        : '${loc.t('ขั้นที่')} $step/3 · ${loc.t(const {1: 'เลือกกล่องที่จะจัดเก็บ', 2: 'ยิงบาร์โค้ดชั้นวาง', 3: 'กดยืนยันจัดเก็บ'}[step]!)}';
    final isRfid = c.scanInputMode == ScanInputMode.rfid;
    final shelving = isRfid && c.shelfStep;
    final found =
        c.transferRfidHits.where((t) => !_excluded.contains(t)).length;
    // While shelving, back returns to the sweep instead of leaving.
    if (shelving) {
      c.systemBackOverride = _backToSweep;
    } else if (identical(c.systemBackOverride, _backToSweep)) {
      c.systemBackOverride = null;
    }

    return ScanCapture(
      // Only while the single-box step is actually waiting for one. The list
      // picker below has its own typed filter (a box you can't scan is
      // exactly why that branch exists) and must keep its own focus.
      enabled: !isRfid && _target == null && !_pickFromList,
      onScan: _resolve,
      child: AutoHideHeader(
        header: StickyHeader(
          onBack: shelving ? _backToSweep : c.backToHome,
          title: Text(loc.t(widget.putaway ? 'จัดเก็บเข้าชั้น' : 'ย้ายตำแหน่ง')),
          subtitle: Text(widget.putaway
              ? '${loc.t('รอจัดเก็บ')} ${_candidates(c).length} ${loc.t('กล่อง')} · $stepHint'
              : loc.t(isRfid
                  ? 'เหนี่ยวไกเพื่อกวาดหลายกล่องพร้อมกัน'
                  : _scanPrompt)),
        ),
        body: Column(
          children: [
            Expanded(
              child: ListView(
                padding: EdgeInsets.fromLTRB(16, 15, 16, bottom + 20),
                children: [
                  if (!shelving) ...[
                    _modeToggle(c, loc),
                    const SizedBox(height: 11),
                  ],
                  if (!isRfid)
                    ..._barcodeBody(c, loc)
                  else if (shelving)
                    ..._shelfBody(c, loc)
                  else
                    ..._rfidBody(c, loc),
                ],
              ),
            ),
            // Pinned under the list so it is reachable however many were read.
            if (isRfid && !shelving && found > 0)
              Padding(
                padding: EdgeInsets.fromLTRB(16, 8, 16, bottom + 12),
                child: _bigButton(
                    '${loc.t(widget.putaway ? 'จัดเก็บลงแร็ค' : 'ย้ายไปแร็ค')} ($found)',
                    _openShelfStep),
              ),
          ],
        ),
      ),
    );
  }

  Widget _modeToggle(AppController c, LocaleController loc) {
    return ScanModeToggle(
      rfidNote: 'หลายกล่อง',
      onChanged: (m) => _setMode(c, m),
    );
  }

  // ── barcode-mode body ──────────────────────────────────────────────────
  List<Widget> _barcodeBody(AppController c, LocaleController loc) {
    final b = _target;
    if (b == null) {
      return [
        Row(
          children: [
            Expanded(
              child: Text(
                  loc.t(_pickFromList
                      ? 'เลือกกล่องจากรายการ'
                      : 'ยิงหรือพิมพ์รหัสกล่อง'),
                  style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w700,
                      color: C.muted)),
            ),
            GestureDetector(
              onTap: () => setState(() => _pickFromList = !_pickFromList),
              child: Text(
                  loc.t(_pickFromList ? 'ยิงบาร์โค้ดแทน' : 'เลือกจากรายการแทน'),
                  style: TextStyle(
                      fontSize: 12.5,
                      color: C.ink2,
                      fontWeight: FontWeight.w600)),
            ),
          ],
        ),
        const SizedBox(height: 8),
        if (_pickFromList) ..._listPicker(c, loc) else _scanField(loc),
        if (_error != null) ...[
          const SizedBox(height: 10),
          Text(_error!,
              style: TextStyle(
                  fontSize: 13, color: C.red, fontWeight: FontWeight.w600)),
        ],
      ];
    }
    return [
      Panel(
        padding: const EdgeInsets.all(16),
        radius: 18,
        child: Row(
          children: [
            Container(
              width: 46,
              height: 46,
              decoration: BoxDecoration(
                  color: C.neutralBg2, borderRadius: BorderRadius.circular(13)),
              child: Icon(Icons.inventory_2_outlined, size: 24, color: C.ink2),
            ),
            const SizedBox(width: 13),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(b.tag,
                      style: const TextStyle(
                          fontSize: 17,
                          fontWeight: FontWeight.w700,
                          fontFamily: 'monospace')),
                  Text(
                      '${c.S?.typeName(b.type) ?? ''} · ${c.S?.whName(b.location['wh']?.toString()) ?? ''}',
                      style: TextStyle(fontSize: 12, color: C.muted)),
                ],
              ),
            ),
            GestureDetector(
              onTap: _changeTarget,
              child: Text(loc.t('เปลี่ยนกล่อง'),
                  style: TextStyle(
                      fontSize: 12.5,
                      color: C.ink2,
                      fontWeight: FontWeight.w600)),
            ),
          ],
        ),
      ),
      const SizedBox(height: 14),
      Panel(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('${loc.t('ตำแหน่งใหม่')} · ${c.selWhName}',
                style:
                    const TextStyle(fontSize: 13, fontWeight: FontWeight.w700)),
            const SizedBox(height: 4),
            Text(loc.t('ยิงบาร์โค้ดของชั้นวางที่จะนำกล่องไปวาง'),
                style: TextStyle(fontSize: 12, color: C.muted)),
            const SizedBox(height: 10),
            if (_dest == null)
              LocationScanField(
                controller: c,
                loc: loc,
                onConfirmed: (l) => setState(() => _dest = l),
              )
            else
              _confirmedLocationCard(
                  loc, _dest!, () => setState(() => _dest = null)),
            if (_error != null) ...[
              const SizedBox(height: 10),
              Text(_error!, style: TextStyle(fontSize: 12.5, color: C.red)),
            ],
            const SizedBox(height: 14),
            SizedBox(
              width: double.infinity,
              child: FilledButton(
                onPressed: (_dest == null || _saving) ? null : _submitSingle,
                style: FilledButton.styleFrom(
                  backgroundColor: C.ink,
                  padding: const EdgeInsets.symmetric(vertical: 14),
                  shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12)),
                ),
                child: Text(_saving
                    ? loc.t('กำลังบันทึก…')
                    : loc.t(widget.putaway
                        ? 'ยืนยันจัดเก็บ'
                        : 'ยืนยันย้ายตำแหน่ง')),
              ),
            ),
          ],
        ),
      ),
    ];
  }

  Widget _scanField(LocaleController loc) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 18),
      decoration: BoxDecoration(
        color: C.surface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: C.fieldBorder, width: 1.5),
      ),
      child: Row(
        children: [
          Icon(widget.putaway ? Icons.move_to_inbox : Icons.sync_alt,
              color: C.muted),
          const SizedBox(width: 11),
          Expanded(
            child: Text(loc.t(_scanPrompt),
                style: TextStyle(
                    fontSize: 14, color: C.muted, fontWeight: FontWeight.w600)),
          ),
        ],
      ),
    );
  }

  List<Widget> _listPicker(AppController c, LocaleController loc) {
    final q = _listSearchCtrl.text.trim().toLowerCase();
    final all = _candidates(c);
    final results = q.isEmpty
        ? all
        : all.where((b) {
            final type = c.S!.typeName(b.type).toLowerCase();
            return b.tag.toLowerCase().contains(q) || type.contains(q);
          }).toList();
    return [
      TextField(
        controller: _listSearchCtrl,
        textCapitalization: TextCapitalization.characters,
        onChanged: (_) => setState(() {}),
        decoration: InputDecoration(
          hintText: loc.t('พิมพ์รหัสหรือประเภทกล่อง'),
          prefixIcon: Icon(Icons.search, color: C.muted),
          isDense: true,
          filled: true,
          fillColor: C.surface,
          border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(14),
              borderSide: BorderSide(color: C.fieldBorder, width: 1.5)),
        ),
      ),
      const SizedBox(height: 10),
      Container(
        constraints: const BoxConstraints(maxHeight: 320),
        decoration: BoxDecoration(
            color: C.surface,
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: C.border)),
        clipBehavior: Clip.antiAlias,
        child: results.isEmpty
            ? Padding(
                padding: const EdgeInsets.symmetric(vertical: 24),
                child: Center(
                    child: Text(loc.t('ไม่พบกล่อง'),
                        style: TextStyle(fontSize: 13, color: C.faint))),
              )
            : ListView.builder(
                shrinkWrap: true,
                itemCount: results.length,
                itemBuilder: (context, i) {
                  final b = results[i];
                  return InkWell(
                    onTap: () => _resolve(b.tag),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 14, vertical: 12),
                      decoration: BoxDecoration(
                        border: i == results.length - 1
                            ? null
                            : Border(bottom: BorderSide(color: C.border)),
                      ),
                      child: Row(
                        children: [
                          Icon(Icons.inventory_2_outlined,
                              size: 18, color: C.muted),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(b.tag,
                                    style: const TextStyle(
                                        fontSize: 14,
                                        fontWeight: FontWeight.w700,
                                        fontFamily: 'monospace')),
                                Text(c.S!.typeName(b.type),
                                    style: TextStyle(
                                        fontSize: 12, color: C.muted)),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  );
                },
              ),
      ),
    ];
  }

  // ── RFID-mode body ──────────────────────────────────────────────────────
  List<Widget> _rfidBody(AppController c, LocaleController loc) {
    final hits = c.transferRfidHits;
    final selected = hits.where((t) => !_excluded.contains(t)).toList();
    return [
      Container(
        width: double.infinity,
        padding: const EdgeInsets.symmetric(vertical: 18),
        decoration: BoxDecoration(
          color: _reading ? C.limeBg : C.surface,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(
              color: _reading ? C.limeBorder : C.fieldBorder, width: 1.5),
        ),
        child: Column(
          children: [
            Icon(Icons.wifi_tethering,
                size: 22, color: _reading ? C.limeDeep : C.muted),
            const SizedBox(height: 6),
            Text(
              loc.t(_reading
                  ? 'กำลังกวาดหา…'
                  : 'เหนี่ยวไกเพื่อกวาดหากล่องหลายใบพร้อมกัน'),
              style: TextStyle(
                  fontSize: 13,
                  color: _reading ? C.limeDeep : C.muted,
                  fontWeight: FontWeight.w600),
            ),
          ],
        ),
      ),
      const SizedBox(height: 14),
      if (hits.isEmpty)
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 12),
          child: Text(
              loc.t(widget.putaway
                  ? 'ยังไม่พบกล่อง — เหนี่ยวไกกวาดเหนือกองกล่องที่จะจัดเก็บ'
                  : 'ยังไม่พบกล่อง — เหนี่ยวไกกวาดเหนือกองกล่องที่จะย้าย'),
              style: TextStyle(fontSize: 12.5, color: C.faint)),
        )
      else ...[
        Row(
          children: [
            Expanded(
              child: Text(
                  '${loc.t('พบ')} ${hits.length} ${loc.t('กล่อง')} · ${loc.t('เลือกย้าย')} ${selected.length}',
                  style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w700,
                      color: C.muted)),
            ),
            GestureDetector(
              onTap: () => setState(() {
                c.transferRfidHits.clear();
                _excluded.clear();
              }),
              child: Text(loc.t('ล้างรายการ'),
                  style: TextStyle(
                      fontSize: 12.5,
                      color: C.orange,
                      fontWeight: FontWeight.w600)),
            ),
          ],
        ),
        const SizedBox(height: 10),
        ...hits.map((tag) {
          final b = c.S?.box(tag);
          final excluded = _excluded.contains(tag);
          return Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: excluded ? C.neutralBg : C.surface,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: C.border),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Checkbox(
                        value: !excluded,
                        onChanged: (v) => setState(() {
                          if (v == true) {
                            _excluded.remove(tag);
                          } else {
                            _excluded.add(tag);
                          }
                        }),
                        activeColor: C.limeDeep,
                      ),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(tag,
                                style: TextStyle(
                                    fontSize: 14,
                                    fontWeight: FontWeight.w700,
                                    fontFamily: 'monospace',
                                    color: excluded ? C.faint : C.ink)),
                            if (b != null)
                              Text(c.S!.typeName(b.type),
                                  style: TextStyle(
                                      fontSize: 11.5, color: C.muted)),
                          ],
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          );
        }),
      ],
    ];
  }

  /// Step two of an RFID putaway/move: one shelf scan for everything chosen.
  List<Widget> _shelfBody(AppController c, LocaleController loc) {
    final selected =
        c.transferRfidHits.where((t) => !_excluded.contains(t)).toList();
    return [
      Panel(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('${selected.length} ${loc.t('กล่อง')} · ${c.selWhName}',
                style:
                    const TextStyle(fontSize: 15, fontWeight: FontWeight.w700)),
            const SizedBox(height: 4),
            Text(selected.join(', '),
                style: TextStyle(
                    fontSize: 12, color: C.muted, fontFamily: 'monospace')),
            const SizedBox(height: 12),
            Text(
                loc.t(
                    'ทั้งชุดไปที่ช่องเดียวกัน — ถ้าคนละช่อง ให้กวาดแยกทีละช่อง'),
                style: TextStyle(fontSize: 11.5, color: C.faint)),
            const SizedBox(height: 10),
            if (_bulkDest == null)
              LocationScanField(
                controller: c,
                loc: loc,
                onConfirmed: (l) => setState(() => _bulkDest = l),
              )
            else
              _confirmedLocationCard(
                  loc, _bulkDest!, () => setState(() => _bulkDest = null)),
            if (_bulkError != null) ...[
              const SizedBox(height: 10),
              Text(_bulkError!,
                  style: TextStyle(fontSize: 12.5, color: C.red, height: 1.4)),
            ],
            const SizedBox(height: 14),
            _bigButton(
              _bulkSaving
                  ? '${loc.t('กำลังบันทึก…')} ($_bulkDone/${selected.length})'
                  : '${loc.t(widget.putaway ? 'ยืนยันจัดเก็บ' : 'ยืนยันย้ายตำแหน่ง')} (${selected.length})',
              (selected.isEmpty || _bulkDest == null || _bulkSaving)
                  ? null
                  : _submitBulk,
            ),
          ],
        ),
      ),
      const SizedBox(height: 8),
      Center(
        child: TextButton(
          onPressed: _bulkSaving ? null : _backToSweep,
          child: Text(loc.t('กลับไปยิง RFID ต่อ')),
        ),
      ),
    ];
  }

  Widget _bigButton(String label, VoidCallback? onPressed) => SizedBox(
        width: double.infinity,
        child: FilledButton(
          onPressed: onPressed,
          style: FilledButton.styleFrom(
            backgroundColor: C.ink,
            padding: const EdgeInsets.symmetric(vertical: 14),
            shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12)),
          ),
          child: Text(label),
        ),
      );

  /// A scanned destination, shown back with a way to clear it. Clearing
  /// returns to the scan field — the only route to a location on this screen.
  Widget _confirmedLocationCard(
      LocaleController loc, Map<String, String> dest, VoidCallback onClear) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(13),
      decoration: BoxDecoration(
        color: C.limeBg,
        borderRadius: BorderRadius.circular(13),
        border: Border.all(color: C.limeBorder, width: 1.5),
      ),
      child: Row(
        children: [
          Icon(Icons.check_circle, size: 19, color: C.limeDeep),
          const SizedBox(width: 9),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(loc.t('ยืนยันช่องแล้ว'),
                    style: TextStyle(
                        fontSize: 11.5,
                        color: C.limeDeep,
                        fontWeight: FontWeight.w600)),
                Text(locationText(dest),
                    style: const TextStyle(
                        fontSize: 18, fontWeight: FontWeight.w800)),
              ],
            ),
          ),
          GestureDetector(
            onTap: onClear,
            child: Text(loc.t('ยิงใหม่'),
                style: TextStyle(
                    fontSize: 12.5,
                    color: C.ink2,
                    fontWeight: FontWeight.w600)),
          ),
        ],
      ),
    );
  }
}
