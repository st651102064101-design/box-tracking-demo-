import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../controllers/app_controller.dart';
import '../services/i18n.dart';
import '../theme.dart';
import '../widgets/common.dart';

/// "เมนูอื่นๆ" — the second (and last) primary-menu slot, for floor actions
/// besides Gate In/Out: looking a box up (Track), ตรวจนับ (Cycle Count), and
/// ค้นหา/เรดาร์ (RFID Locate — finds a box that already has a tag, doesn't
/// bind one).
///
/// Shelf work sits below: putaway (boxes received but not shelved), moving a
/// box, checking what a shelf holds, and registering a new box (ends in
/// binding a tag, so RFID handhelds only).
class MoreHubScreen extends StatelessWidget {
  const MoreHubScreen({super.key});

  /// Same physical number-key convention as HomeScreen — matches the [1]-[8]
  /// badges each _tile shows below.
  static const _keyActions = <int, String>{
    1: 'track',
    2: 'cycleCount',
    3: 'locate',
    4: 'tagReadWrite',
    5: 'putaway',
    6: 'transfer',
    7: 'binCheck',
    8: 'register',
    9: 'summary',
  };

  KeyEventResult _onKey(AppController c, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final digit = _digitFor(event.logicalKey);
    if (digit == null) return KeyEventResult.ignored;
    final action = _keyActions[digit];
    if (action == null) return KeyEventResult.ignored;
    switch (action) {
      case 'track':
        c.goTrack();
        break;
      case 'cycleCount':
        c.goCycleCount();
        break;
      case 'locate':
        if (c.hasIntegratedRfid) c.goLocate();
        break;
      case 'tagReadWrite':
        if (c.hasIntegratedRfid) c.goTagReadWrite();
        break;
      case 'putaway':
        c.goPutaway();
        break;
      case 'transfer':
        c.goTransfer();
        break;
      case 'summary':
        c.goSummary();
        break;
      case 'binCheck':
        c.goLocationInquiry();
        break;
      case 'register':
        if (c.hasIntegratedRfid) c.goBoxRegister();
        break;
    }
    return KeyEventResult.handled;
  }

  static final _topRow = {
    LogicalKeyboardKey.digit0: 0,
    LogicalKeyboardKey.digit1: 1,
    LogicalKeyboardKey.digit2: 2,
    LogicalKeyboardKey.digit3: 3,
    LogicalKeyboardKey.digit4: 4,
    LogicalKeyboardKey.digit5: 5,
    LogicalKeyboardKey.digit6: 6,
    LogicalKeyboardKey.digit7: 7,
    LogicalKeyboardKey.digit8: 8,
    LogicalKeyboardKey.digit9: 9,
  };
  static final _numpad = {
    LogicalKeyboardKey.numpad0: 0,
    LogicalKeyboardKey.numpad1: 1,
    LogicalKeyboardKey.numpad2: 2,
    LogicalKeyboardKey.numpad3: 3,
    LogicalKeyboardKey.numpad4: 4,
    LogicalKeyboardKey.numpad5: 5,
    LogicalKeyboardKey.numpad6: 6,
    LogicalKeyboardKey.numpad7: 7,
    LogicalKeyboardKey.numpad8: 8,
    LogicalKeyboardKey.numpad9: 9,
  };

  static int? _digitFor(LogicalKeyboardKey key) => _topRow[key] ?? _numpad[key];

  @override
  Widget build(BuildContext context) {
    final c = context.watch<AppController>();
    final loc = context.watch<LocaleController>();
    final bottom = MediaQuery.of(context).padding.bottom;

    return Focus(
      autofocus: true,
      onKeyEvent: (node, event) => _onKey(c, event),
      child: AutoHideHeader(
        header: StickyHeader(
          onBack: c.backToHome,
          title: Text(loc.t('เมนูอื่นๆ')),
        ),
        body: Column(
          children: [
            Expanded(
              child: ListView(
                padding: EdgeInsets.fromLTRB(16, 15, 16, bottom + 20),
                children: [
                  _tile(
                    number: 1,
                    icon: Icons.search,
                    color: C.ink2,
                    bg: C.neutralBg,
                    title: loc.t('ค้นหา / ตรวจสอบกล่อง'),
                    sub: loc.t('ดูว่ากล่องอยู่ไหน และประวัติการเคลื่อนไหว'),
                    onTap: c.goTrack,
                  ),
                  const SizedBox(height: 10),
                  _tile(
                    number: 2,
                    icon: Icons.checklist,
                    color: C.menuOrange,
                    bg: C.menuOrangeBg,
                    title: loc.t('ตรวจนับ'),
                    sub: loc.t('นับของบนชั้นแล้วเทียบกับระบบ'),
                    onTap: c.goCycleCount,
                  ),
                  if (c.hasIntegratedRfid) ...[
                    const SizedBox(height: 10),
                    _tile(
                      number: 3,
                      icon: Icons.radar,
                      color: C.menuOrange,
                      bg: C.menuOrangeBg,
                      title: loc.t('ค้นหา/เรดาร์'),
                      sub: loc.t('หากล่องที่มีแท็กด้วยคลื่นวิทยุ'),
                      onTap: c.goLocate,
                    ),
                    const SizedBox(height: 10),
                    _tile(
                      number: 4,
                      icon: Icons.edit_note,
                      color: C.menuBlue,
                      bg: C.menuBlueBg,
                      title: loc.t('อ่าน/เขียนแท็ก'),
                      sub: loc.t('อ่านหรือเขียนข้อมูลในแท็ก RFID'),
                      onTap: c.goTagReadWrite,
                    ),
                  ],
                  const SizedBox(height: 10),
                  _tile(
                    number: 5,
                    icon: Icons.move_to_inbox,
                    color: C.menuBlue,
                    bg: C.menuBlueBg,
                    title: loc.t('จัดเก็บเข้าชั้น'),
                    sub: loc.t('เอากล่องที่รอจัดเก็บไปวางบนชั้น'),
                    onTap: c.goPutaway,
                  ),
                  const SizedBox(height: 10),
                  _tile(
                    number: 6,
                    icon: Icons.sync_alt,
                    color: C.menuBlue,
                    bg: C.menuBlueBg,
                    title: loc.t('ย้ายตำแหน่ง'),
                    sub: loc.t('ย้ายกล่องที่อยู่บนชั้นไปช่องอื่น'),
                    onTap: c.goTransfer,
                  ),
                  const SizedBox(height: 10),
                  _tile(
                    number: 7,
                    icon: Icons.shelves,
                    color: C.ink2,
                    bg: C.neutralBg,
                    title: loc.t('เช็คช่อง'),
                    sub: loc.t('ยิงชั้นวางเพื่อดูว่าควรมีกล่องอะไร'),
                    onTap: c.goLocationInquiry,
                  ),
                  const SizedBox(height: 10),
                  _tile(
                    number: 9,
                    icon: Icons.bar_chart,
                    color: C.ink2,
                    bg: C.neutralBg,
                    title: loc.t('สรุปคลัง'),
                    sub: loc.t('จำนวนกล่องในคลังนี้ แยกตามสถานะ'),
                    onTap: c.goSummary,
                  ),
                  if (c.hasIntegratedRfid) ...[
                    const SizedBox(height: 10),
                    _tile(
                      number: 8,
                      icon: Icons.add_box_outlined,
                      color: C.menuOrange,
                      bg: C.menuOrangeBg,
                      title: loc.t('ลงทะเบียนกล่องใหม่'),
                      sub: loc.t('สร้างกล่องใหม่และผูกแท็ก'),
                      onTap: c.goBoxRegister,
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _tile({
    required int number,
    required IconData icon,
    required Color color,
    required Color bg,
    required String title,
    required String sub,
    required VoidCallback onTap,
  }) {
    return Material(
      color: C.surface,
      borderRadius: BorderRadius.circular(18),
      child: InkWell(
        borderRadius: BorderRadius.circular(18),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
          decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(18),
              border: Border.all(color: C.border)),
          child: Row(
            children: [
              Container(
                width: 48,
                height: 48,
                decoration: BoxDecoration(
                    color: bg, borderRadius: BorderRadius.circular(13)),
                child: Icon(icon, color: color, size: 25),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(title,
                        style: const TextStyle(
                            fontSize: 16, fontWeight: FontWeight.w700)),
                    Text(sub, style: TextStyle(fontSize: 12.5, color: C.muted)),
                  ],
                ),
              ),
              Container(
                width: 22,
                height: 22,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                    color: C.neutralBg, borderRadius: BorderRadius.circular(7)),
                child: Text('$number',
                    style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w800,
                        color: C.ink2,
                        fontFamily: 'monospace')),
              ),
              const SizedBox(width: 6),
              Icon(Icons.chevron_right, color: C.chevron, size: 22),
            ],
          ),
        ),
      ),
    );
  }
}
