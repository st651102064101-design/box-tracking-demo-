import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../controllers/app_controller.dart';
import '../models/box.dart';
import '../services/i18n.dart';
import '../theme.dart';
import '../widgets/common.dart';

class HomeScreen extends StatelessWidget {
  const HomeScreen({super.key});

  /// Physical number-key shortcuts for the MC3390R's side keypad, matching
  /// the [1]-[4] badges each _MenuTile shows — "press 1, land on Gate Out"
  /// without touching the screen at all, for an operator whose hands are
  /// already full of a box. Both the top-row digit and the numeric-keypad
  /// variant are handled since which one a given handheld's keymap actually
  /// sends isn't something this app controls. Only fires on key-down (not
  /// up/repeat) and only once per tile is even visible — a gate posted
  /// IN-only or OUT-only hides the tile that wouldn't work anyway, so its
  /// number does nothing rather than silently jumping to a menu item the
  /// operator can't see.
  ///
  /// Home keeps the two things every operator needs on every single scan
  /// (Gate In/Out) plus one hub for everything else — ตรวจนับ / ค้นหา/เรดาร์ /
  /// ติดตามกล่อง live inside MoreHubScreen, which itself excludes anything
  /// Putaway/rack/RFID-binding (see more_hub_screen.dart).
  static const _keyActions = <int, String>{
    1: 'out',
    2: 'in',
    3: 'receive',
    4: 'moreHub',
  };

  KeyEventResult _onKey(AppController c, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final digit = _digitFor(event.logicalKey);
    if (digit == null) return KeyEventResult.ignored;
    final action = _keyActions[digit];
    if (action == null) return KeyEventResult.ignored;
    switch (action) {
      case 'out':
        if (c.canScan && c.currentGateType != 'in') c.goScanOut();
        break;
      case 'in':
        if (c.canScan && c.currentGateType != 'out') c.goScanIn();
        break;
      case 'receive':
        if (c.canScan && c.currentGateType != 'out') c.goReceive();
        break;
      case 'moreHub':
        c.goMoreHub();
        break;
    }
    return KeyEventResult.handled;
  }

  static final _topRow = {
    LogicalKeyboardKey.digit1: 1,
    LogicalKeyboardKey.digit2: 2,
    LogicalKeyboardKey.digit3: 3,
    LogicalKeyboardKey.digit4: 4,
  };
  static final _numpad = {
    LogicalKeyboardKey.numpad1: 1,
    LogicalKeyboardKey.numpad2: 2,
    LogicalKeyboardKey.numpad3: 3,
    LogicalKeyboardKey.numpad4: 4,
  };

  static int? _digitFor(LogicalKeyboardKey key) => _topRow[key] ?? _numpad[key];

  @override
  Widget build(BuildContext context) {
    final c = context.watch<AppController>();
    final loc = context.watch<LocaleController>();
    final top = MediaQuery.of(context).padding.top;
    final bottom = MediaQuery.of(context).padding.bottom;

    return Focus(
      autofocus: true,
      onKeyEvent: (node, event) => _onKey(c, event),
      child: AutoHideHeader(
        header: Padding(
          padding: EdgeInsets.fromLTRB(18, top + 14, 18, 6),
          child: Row(
            children: [
              // The operator's name is the most important thing on this screen:
              // if the wrong person is signed in, it has to be noticeable
              // before a scan is committed — and fixable in one tap.
              Expanded(
                child: InkWell(
                  borderRadius: BorderRadius.circular(10),
                  onTap: () => _openHandover(context, c),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Row(
                          children: [
                            Flexible(
                              child: Text(c.user,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                      fontSize: 17,
                                      fontWeight: FontWeight.w700,
                                      letterSpacing: -0.3)),
                            ),
                            const SizedBox(width: 4),
                            Icon(Icons.expand_more, size: 17, color: C.chevron),
                          ],
                        ),
                        Text(
                            c.postConfirmed
                                ? '${c.selWhName} · ${loc.t('ประตู')} ${c.gate}${_gateDirSuffix(c.currentGateType, loc)}'
                                : loc.t('ยังไม่ได้เลือกคลัง/ประตู'),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 12, color: C.muted)),
                      ],
                    ),
                  ),
                ),
              ),
              OnlineChip(online: c.onlineDisplay, onTap: c.onlineChipTap),
              const SizedBox(width: 8),
              RoundIconButton(
                  icon: Icons.settings_outlined,
                  onTap: () => c.go(Screen.settings),
                  size: 38),
            ],
          ),
        ),
        body: Column(
          children: [
            Expanded(
              child: ListView(
                padding: EdgeInsets.fromLTRB(18, 14, 18, bottom + 20),
                children: [
                  if (!c.connected)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 14),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 15, vertical: 12),
                        decoration: BoxDecoration(
                          color: C.orangeBg,
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(color: C.orangeBorder),
                        ),
                        child: Text(
                          loc.t(
                              'ยังไม่ได้เชื่อมข้อมูลกับระบบหลัก — ไปที่ตั้งค่าเพื่อเชื่อมต่อ หรือใส่ข้อมูลตัวอย่าง'),
                          style: TextStyle(
                              fontSize: 12.5,
                              color: C.orange,
                              fontWeight: FontWeight.w600,
                              height: 1.45),
                        ),
                      ),
                    ),
                  ...(c.postConfirmed
                      ? _confirmedBody(context, c)
                      : _postPickerBody(c, loc)),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// รอยิงบัตรแล้ว แต่ยังไม่ได้ยืนยันคลัง/ประตูของรอบทำงานนี้ — "งานหลัก" ยังไม่โผล่
/// จนกว่าจะเลือกคลังแล้วเลือกประตูให้ครบ (ดู [AppController.selectPendingWh] /
/// [AppController.confirmPost])
List<Widget> _postPickerBody(AppController c, LocaleController loc) {
  final whs = c.warehouseList;
  if (whs.isEmpty) {
    return [
      const SizedBox(height: 16),
      _Note(loc.t('ยังไม่มีคลังในระบบ — ไปเพิ่มคลังที่ระบบหลักก่อน')),
    ];
  }
  final pendingWh = c.pendingWh;
  if (pendingWh == null) {
    final showLast = c.hasLastSelection &&
        whs.any((w) => (w['id'] ?? '').toString() == c.lastWh);
    return [
      const SizedBox(height: 16),
      Caption(loc.t('เลือกคลัง')),
      const SizedBox(height: 10),
      if (showLast) ...[
        _WhPickTile(
          name: '${c.lastWhName} · ${loc.t('ประตู')} ${c.lastGate}',
          tag: loc.t('ล่าสุด'),
          icon: Icons.history,
          onTap: c.useLastPost,
        ),
        const SizedBox(height: 9),
      ],
      ...whs.map((w) {
        final id = (w['id'] ?? '').toString();
        return Padding(
          padding: const EdgeInsets.only(bottom: 9),
          child: _WhPickTile(
            name: (w['name'] ?? id).toString(),
            onTap: () => c.selectPendingWh(id),
          ),
        );
      }),
    ];
  }
  final gates = c.S?.gatesOf(pendingWh) ?? const [];
  final whName = c.S?.whName(pendingWh) ?? pendingWh;
  final gateTypes = c.S?.gateTypesOf(pendingWh) ?? const {};
  return [
    const SizedBox(height: 16),
    Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        Expanded(child: Caption('${loc.t('เลือกประตู')} · $whName')),
        InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: c.clearPendingWh,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
            child: Text(loc.t('เปลี่ยนคลัง'),
                style: TextStyle(
                    fontSize: 12.5,
                    color: C.muted,
                    fontWeight: FontWeight.w600)),
          ),
        ),
      ],
    ),
    const SizedBox(height: 10),
    Wrap(
      spacing: 9,
      runSpacing: 9,
      children: gates
          .map((g) => _GatePickChip(
                label: '$g',
                type: gateTypes['$g'] ?? 'both',
                onTap: () => c.confirmPost(pendingWh, g),
              ))
          .toList(),
    ),
  ];
}

/// The receive-and-ship system: two buttons a gloved thumb cannot miss. A
/// one-way gate shows only its own direction, as on the full home.
List<Widget> _receiveShipBody(AppController c, LocaleController loc) {
  return [
    if (!c.canScan)
      _Note(loc.t('บัญชีนี้เป็นสิทธิ์ผู้ชม — บันทึกเข้า/ออกไม่ได้')),
    if (c.canScan && c.currentGateType != 'out') ...[
      _BigJob(
        icon: Icons.move_to_inbox,
        title: loc.t('รับเข้า'),
        color: C.menuOrange,
        bg: C.menuOrangeBg,
        onTap: c.goReceive,
      ),
      const SizedBox(height: 14),
      _BigJob(
        icon: Icons.south_rounded,
        title: loc.t('รับคืน'),
        color: C.menuGreen,
        bg: C.menuGreenBg,
        onTap: c.goScanIn,
      ),
      const SizedBox(height: 14),
    ],
    if (c.canScan && c.currentGateType != 'in')
      _BigJob(
        icon: Icons.north_rounded,
        title: loc.t('จ่ายออก'),
        color: C.menuBlue,
        bg: C.menuBlueBg,
        onTap: c.goScanOut,
      ),
    if (c.outbox.isNotEmpty) ...[
      const SizedBox(height: 14),
      _OutboxBanner(count: c.outbox.length, onSync: c.toggleOnline),
    ],
  ];
}

class _BigJob extends StatelessWidget {
  final IconData icon;
  final String title;
  final Color color;
  final Color bg;
  final VoidCallback onTap;
  const _BigJob({
    required this.icon,
    required this.title,
    required this.color,
    required this.bg,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Material(
      color: bg,
      borderRadius: BorderRadius.circular(26),
      child: InkWell(
        borderRadius: BorderRadius.circular(26),
        onTap: onTap,
        child: Container(
          height: 140,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(26),
            border: Border.all(color: color, width: 2),
          ),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, size: 56, color: color),
              const SizedBox(height: 6),
              Text(title,
                  style: TextStyle(
                      fontSize: 30,
                      fontWeight: FontWeight.w900,
                      color: color)),
            ],
          ),
        ),
      ),
    );
  }
}

/// คลัง/ประตูยืนยันแล้ว — สถิติ + "งานหลัก" ตามปกติ
List<Widget> _confirmedBody(BuildContext context, AppController c) {
  final loc = context.watch<LocaleController>();
  if (c.receiveShipOnly) return _receiveShipBody(c, loc);
  return [
    Row(
      children: [
        Expanded(
          child: _Stat(
            value: '${c.warehouseCount}',
            label: loc.t('ในคลัง'),
            onTap: () => _showBoxListSheet(context, c,
                title: loc.t('กล่องในคลัง'), status: 'warehouse'),
          ),
        ),
        const SizedBox(width: 9),
        Expanded(
          child: _Stat(
            value: '${c.outCount}',
            label: loc.t('ออกอยู่'),
            valueColor: C.orange,
            onTap: () => _showBoxListSheet(context, c,
                title: loc.t('กล่องที่ออกอยู่'), status: 'out'),
          ),
        ),
        const SizedBox(width: 9),
        Expanded(
          child: _TodayStat(
            inN: c.todayIn,
            outN: c.todayOut,
            onTap: () => _showTodayEventsSheet(context, c),
          ),
        ),
      ],
    ),
    if (c.emp != null && c.isVisiting(c.emp!))
      Padding(
        padding: const EdgeInsets.only(top: 14),
        child: _Note(
            '${loc.t('คุณประจำ')} ${c.S?.whName(c.emp!.wh) ?? c.emp!.wh} '
            '${loc.t('— รายการที่ยิงจะบันทึกที่')} ${c.selWhName} ${loc.t('ประตู')} ${c.gate}'),
      ),
    if (!c.canScan)
      Padding(
        padding: const EdgeInsets.only(top: 14),
        child: _Note(loc.t(
            'บัญชีนี้เป็นสิทธิ์ผู้ชม — ค้นหากล่องได้ แต่บันทึกเข้า/ออกไม่ได้')),
      ),
    const SizedBox(height: 16),
    // Numbered [1]-[3] — matches the physical number-key bindings
    // (HomeScreen's KeyboardListener) so the badge an operator sees is the
    // same digit that jumps here from the keyboard. Colour groups follow
    // one convention throughout: green = inbound, blue = outbound/transfer,
    // red = everything-else. Home only keeps Gate In/Out plus one hub for
    // the rest (ตรวจนับ / ค้นหา/เรดาร์ / ติดตามกล่อง —
    // MoreHubScreen leaves out anything Putaway/rack/RFID-binding).
    // ประตูที่ตั้งเป็น IN หรือ OUT อย่างเดียว (ไม่ใช่ both) แสดงได้แค่เมนูที่ตรงทิศทาง
    // ของประตูนั้น — กันไม่ให้ยิงกล่องออกจากประตูที่ตั้งไว้เป็นทางเข้าอย่างเดียว (หรือกลับกัน)
    if (c.canScan && c.currentGateType != 'in') ...[
      _MenuTile(
        number: 1,
        icon: Icons.local_shipping_outlined,
        color: C.menuBlue,
        bg: C.menuBlueBg,
        title: loc.t('จ่ายออก'),
        sub: 'Gate Out',
        onTap: c.goScanOut,
      ),
      const SizedBox(height: 10),
    ],
    if (c.canScan && c.currentGateType != 'out') ...[
      _MenuTile(
        number: 2,
        icon: Icons.inventory_2_outlined,
        color: C.menuGreen,
        bg: C.menuGreenBg,
        title: loc.t('รับคืน'),
        sub: 'Return',
        onTap: c.goScanIn,
      ),
      const SizedBox(height: 10),
      _MenuTile(
        number: 3,
        icon: Icons.move_to_inbox,
        color: C.menuOrange,
        bg: C.menuOrangeBg,
        title: loc.t('รับเข้า'),
        sub: 'Receive',
        onTap: c.goReceive,
      ),
      const SizedBox(height: 10),
    ],
    _MenuTile(
      number: 4,
      icon: Icons.apps_outlined,
      color: C.red,
      bg: C.redBg,
      title: loc.t('เมนูอื่นๆ'),
      sub: 'Track / Count / Report',
      onTap: c.goMoreHub,
    ),
    if (c.outbox.isNotEmpty) ...[
      const SizedBox(height: 14),
      _OutboxBanner(count: c.outbox.length, onSync: c.toggleOnline),
    ],
  ];
}

/// Shared shell every detail sheet on this screen uses — drag handle,
/// scroll-capped growth, safe-area bottom padding. Kept as one function so
/// a screen too short for the full list (see the earlier "BOTTOM
/// OVERFLOWED" fix on the handover sheet) is fixed everywhere at once.
void _showDetailSheet(BuildContext context,
    {required String title, required List<Widget> children}) {
  showModalBottomSheet<void>(
    context: context,
    backgroundColor: Colors.transparent,
    isScrollControlled: true,
    builder: (sheetCtx) => Container(
      margin: EdgeInsets.fromLTRB(
          12, 12, 12, 12 + MediaQuery.of(sheetCtx).padding.bottom),
      constraints:
          BoxConstraints(maxHeight: MediaQuery.of(sheetCtx).size.height * 0.78),
      padding: const EdgeInsets.fromLTRB(18, 12, 18, 18),
      decoration: BoxDecoration(
          color: C.surface, borderRadius: BorderRadius.circular(22)),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Center(
            child: Container(
              width: 36,
              height: 4,
              margin: const EdgeInsets.only(bottom: 14),
              decoration: BoxDecoration(
                  color: C.border2, borderRadius: BorderRadius.circular(2)),
            ),
          ),
          Text(title,
              style:
                  const TextStyle(fontSize: 17, fontWeight: FontWeight.w700)),
          const SizedBox(height: 12),
          Flexible(
              child: SingleChildScrollView(child: Column(children: children))),
        ],
      ),
    ),
  );
}

Widget _detailRow(
    {required String title, required String subtitle, Widget? trailing}) {
  return Padding(
    padding: const EdgeInsets.only(bottom: 8),
    child: Container(
      padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 11),
      decoration: BoxDecoration(
        color: C.neutralBg,
        borderRadius: BorderRadius.circular(13),
        border: Border.all(color: C.border),
      ),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(title,
                    style: const TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w700,
                        fontFamily: 'monospace')),
                Text(subtitle, style: TextStyle(fontSize: 12, color: C.muted)),
              ],
            ),
          ),
          if (trailing != null) trailing,
        ],
      ),
    ),
  );
}

/// "ในคลัง" / "ออกอยู่" stat tap — the actual list of boxes behind that
/// number, not just the count. [status] matches Box.status directly.
void _showBoxListSheet(BuildContext context, AppController c,
    {required String title, required String status}) {
  final loc = context.read<LocaleController>();
  final S = c.S;
  final boxes = (S?.boxes ?? const <Box>[])
      .where((b) => b.status == status)
      .toList()
    ..sort((a, b) => a.tag.compareTo(b.tag));

  // Grouped by product type first, box tags listed underneath each — the
  // question standing at a shelf is "which type is this", not "give me
  // every box alphabetically with the type buried in a subtitle line", and
  // it reaches the answer in one tap with no dropdown/picker step at all.
  final byType = <String, List<Box>>{};
  for (final b in boxes) {
    byType.putIfAbsent(b.type ?? '', () => []).add(b);
  }
  final typeIds = byType.keys.toList()
    ..sort((a, b) => (S?.typeName(a) ?? a).compareTo(S?.typeName(b) ?? b));

  final children = <Widget>[];
  if (boxes.isEmpty) {
    children.add(Padding(
      padding: const EdgeInsets.symmetric(vertical: 20),
      child: Center(
          child: Text(loc.t('ไม่มีกล่อง'),
              style: TextStyle(fontSize: 13, color: C.faint))),
    ));
  } else {
    for (final typeId in typeIds) {
      final group = byType[typeId]!;
      children.add(_sectionHeader(S?.typeName(typeId) ?? typeId, group.length));
      if (status == 'out') {
        // A box out with a customer is looked up by "whose shelf/truck is
        // this on", not "which type" alone — nesting a customer sub-header
        // inside each type group answers that in the same one tap, instead
        // of leaving the customer as a subtitle line the operator has to
        // read on every single row to tell two customers' boxes apart.
        final byCust = <String, List<Box>>{};
        for (final b in group) {
          byCust.putIfAbsent(b.customer, () => []).add(b);
        }
        final custIds = byCust.keys.toList()
          ..sort((a, b) {
            // Boxes with no customer on file sort last, after every named one.
            if (a.isEmpty != b.isEmpty) return a.isEmpty ? 1 : -1;
            return S!.custName(a).compareTo(S.custName(b));
          });
        for (final custId in custIds) {
          final custGroup = byCust[custId]!;
          children.add(_subsectionHeader(
              custId.isEmpty ? loc.t('ไม่ระบุลูกค้า') : S!.custName(custId),
              custGroup.length));
          children.addAll(custGroup.map((b) => _detailRow(
                title: b.tag,
                subtitle: S!.typeName(b.type) +
                    (b.doNo.isNotEmpty ? ' · ${b.doNo}' : ''),
              )));
        }
      } else {
        children.addAll(group.map((b) => _detailRow(
              title: b.tag,
              subtitle: [
                S!.whName(b.location['wh']?.toString()),
                if ((b.location['zone'] ?? '').toString().isNotEmpty)
                  '${loc.t('โซน')} ${b.location['zone']}',
              ].join(' · '),
            )));
      }
    }
  }

  _showDetailSheet(
    context,
    title: '$title (${boxes.length})',
    children: children,
  );
}

/// Type-group header shared by the box-list sheet and the today-events
/// sheet — name left, count right.
Widget _sectionHeader(String label, int count) => Padding(
      padding: const EdgeInsets.fromLTRB(2, 14, 2, 6),
      child: Row(
        children: [
          Expanded(
            child: Text(label,
                style:
                    const TextStyle(fontSize: 13, fontWeight: FontWeight.w800)),
          ),
          Text('$count',
              style: TextStyle(
                  fontSize: 12, fontWeight: FontWeight.w700, color: C.muted)),
        ],
      ),
    );

/// Customer sub-header nested under a type group — indented and lighter
/// weight than [_sectionHeader] so the two levels stay visually distinct at
/// a glance.
Widget _subsectionHeader(String label, int count) => Padding(
      padding: const EdgeInsets.fromLTRB(10, 6, 2, 4),
      child: Row(
        children: [
          Icon(Icons.person_outline, size: 13, color: C.faint),
          const SizedBox(width: 5),
          Expanded(
            child: Text(label,
                style: TextStyle(
                    fontSize: 12, fontWeight: FontWeight.w700, color: C.ink2)),
          ),
          Text('$count',
              style: TextStyle(
                  fontSize: 11.5, fontWeight: FontWeight.w600, color: C.faint)),
        ],
      ),
    );

/// "วันนี้" stat tap — every in/out event from today. A toggle picks รับ vs
/// ออก instead of showing both mixed in one chronological list — the
/// question standing at the counter is "what came in today" or "what went
/// out today", not "everything, sorted by time, tell them apart yourself".
void _showTodayEventsSheet(BuildContext context, AppController c) {
  final events = (c.S?.events ?? const [])
      .whereType<Map>()
      .map((e) => Map<String, dynamic>.from(e))
      .where((e) {
    final dir = e['dir'];
    if (dir != 'in' && dir != 'in-new' && dir != 'out') return false;
    final ts = e['ts']?.toString();
    if (ts == null) return false;
    final d = DateTime.tryParse(ts)?.toLocal();
    if (d == null) return false;
    final n = DateTime.now();
    return d.year == n.year && d.month == n.month && d.day == n.day;
  }).toList()
    ..sort((a, b) =>
        (b['ts']?.toString() ?? '').compareTo(a['ts']?.toString() ?? ''));

  showModalBottomSheet<void>(
    context: context,
    backgroundColor: Colors.transparent,
    isScrollControlled: true,
    builder: (sheetCtx) => _TodayEventsSheet(c: c, events: events),
  );
}

class _TodayEventsSheet extends StatefulWidget {
  final AppController c;
  final List<Map<String, dynamic>> events;
  const _TodayEventsSheet({required this.c, required this.events});
  @override
  State<_TodayEventsSheet> createState() => _TodayEventsSheetState();
}

class _TodayEventsSheetState extends State<_TodayEventsSheet> {
  late bool _showOut;

  @override
  void initState() {
    super.initState();
    final inN = widget.events.where((e) => e['dir'] != 'out').length;
    final outN = widget.events.length - inN;
    // Whichever side actually has something today opens first — a device
    // that's mostly receiving today shouldn't default to an empty ออก tab.
    _showOut = outN > 0 && inN == 0;
  }

  @override
  Widget build(BuildContext context) {
    final loc = context.watch<LocaleController>();
    final S = widget.c.S;
    final inEvents = widget.events.where((e) => e['dir'] != 'out').toList();
    final outEvents = widget.events.where((e) => e['dir'] == 'out').toList();
    final shown = _showOut ? outEvents : inEvents;

    String typeNameOf(String tag) {
      final b = S?.box(tag);
      final name = b?.type != null ? S?.typeName(b!.type) : null;
      return (name == null || name.isEmpty) ? loc.t('ไม่ทราบประเภท') : name;
    }

    String rowSubtitle(Map<String, dynamic> e) {
      final ts = DateTime.tryParse(e['ts']?.toString() ?? '')?.toLocal();
      final time = ts == null
          ? ''
          : '${ts.hour.toString().padLeft(2, '0')}:${ts.minute.toString().padLeft(2, '0')}';
      final who = (e['recorder'] ?? '').toString();
      return [time, if (who.isNotEmpty) who].join(' · ');
    }

    // Grouped by type always (never a flat list, never a dropdown) — เข้า
    // groups by type only; ออก nests a customer sub-header inside each type
    // group too, same shape _showBoxListSheet uses for "กล่องที่ออกอยู่".
    final byType = <String, List<Map<String, dynamic>>>{};
    for (final e in shown) {
      byType
          .putIfAbsent(typeNameOf((e['tag'] ?? '').toString()), () => [])
          .add(e);
    }
    final typeNames = byType.keys.toList()..sort();

    final children = <Widget>[];
    if (shown.isEmpty) {
      children.add(Padding(
        padding: const EdgeInsets.symmetric(vertical: 20),
        child: Center(
            child: Text(loc.t('ยังไม่มีรายการวันนี้'),
                style: TextStyle(fontSize: 13, color: C.faint))),
      ));
    } else {
      for (final typeName in typeNames) {
        final group = byType[typeName]!;
        children.add(_sectionHeader(typeName, group.length));
        if (_showOut) {
          final byCust = <String, List<Map<String, dynamic>>>{};
          for (final e in group) {
            final b = S?.box((e['tag'] ?? '').toString());
            final custId = b?.customer ?? '';
            byCust.putIfAbsent(custId, () => []).add(e);
          }
          final custIds = byCust.keys.toList()
            ..sort((a, b) {
              if (a.isEmpty != b.isEmpty) return a.isEmpty ? 1 : -1;
              return S!.custName(a).compareTo(S.custName(b));
            });
          for (final custId in custIds) {
            final custGroup = byCust[custId]!;
            children.add(_subsectionHeader(
                custId.isEmpty ? loc.t('ไม่ระบุลูกค้า') : S!.custName(custId),
                custGroup.length));
            children.addAll(custGroup.map((e) => _detailRow(
                  title: (e['tag'] ?? '').toString(),
                  subtitle: rowSubtitle(e),
                )));
          }
        } else {
          children.addAll(group.map((e) => _detailRow(
                title: (e['tag'] ?? '').toString(),
                subtitle: rowSubtitle(e),
              )));
        }
      }
    }

    final bottom = MediaQuery.of(context).padding.bottom;
    return Container(
      margin: EdgeInsets.fromLTRB(12, 12, 12, 12 + bottom),
      constraints:
          BoxConstraints(maxHeight: MediaQuery.of(context).size.height * 0.78),
      padding: const EdgeInsets.fromLTRB(18, 12, 18, 18),
      decoration: BoxDecoration(
          color: C.surface, borderRadius: BorderRadius.circular(22)),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Center(
            child: Container(
              width: 36,
              height: 4,
              margin: const EdgeInsets.only(bottom: 14),
              decoration: BoxDecoration(
                  color: C.border2, borderRadius: BorderRadius.circular(2)),
            ),
          ),
          Text('${loc.t('วันนี้')} (${widget.events.length})',
              style:
                  const TextStyle(fontSize: 17, fontWeight: FontWeight.w700)),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: _dirTab(
                    label: '${loc.t('รับ')} (${inEvents.length})',
                    selected: !_showOut,
                    color: C.isDark ? Colors.white : C.limeDeep,
                    bg: C.limeBg,
                    onTap: () => setState(() => _showOut = false)),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: _dirTab(
                    label: '${loc.t('ออก')} (${outEvents.length})',
                    selected: _showOut,
                    color: C.orange,
                    bg: C.orangeBg,
                    onTap: () => setState(() => _showOut = true)),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Flexible(
              child: SingleChildScrollView(child: Column(children: children))),
        ],
      ),
    );
  }

  Widget _dirTab(
      {required String label,
      required bool selected,
      required Color color,
      required Color bg,
      required VoidCallback onTap}) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 10),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: selected ? bg : C.neutralBg,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: selected ? color : C.border, width: 1.5),
        ),
        child: Text(label,
            style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w800,
                color: selected ? color : C.muted)),
      ),
    );
  }
}

/// Handover sheet: end this person's session, or hand the device to the next
/// one. Both do the same thing — return to the badge screen — because a
/// handover *is* the sign-out. The device itself stays signed in and stationed
/// where it is, so the next operator is one badge scan away from working.
void _openHandover(BuildContext context, AppController c) {
  final loc = context.read<LocaleController>();
  showModalBottomSheet<void>(
    context: context,
    backgroundColor: Colors.transparent,
    // Default (isScrollControlled: false) caps the sheet at ~half the
    // screen — fine on a phone, but this device's short/wide display left
    // "เปลี่ยนคน / จบงาน" + up to two more action tiles with nowhere to go
    // ("BOTTOM OVERFLOWED BY 81 PIXELS"). isScrollControlled lets it grow to
    // fit its content up to the full screen height instead of a fixed cap;
    // the SingleChildScrollView below is the fallback for whatever's left
    // over on a screen too short even for that.
    isScrollControlled: true,
    builder: (sheetCtx) => Container(
      margin: EdgeInsets.fromLTRB(
          12, 12, 12, 12 + MediaQuery.of(sheetCtx).padding.bottom),
      padding: const EdgeInsets.fromLTRB(18, 12, 18, 18),
      decoration: BoxDecoration(
          color: C.surface, borderRadius: BorderRadius.circular(22)),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Same drag-handle bar the PIN pad sheet uses — this sheet drags
            // down to dismiss same as any modal sheet, but with padding.all
            // the same on every edge there was nothing visually marking that
            // affordance the way iOS's own sheets always do.
            Center(
              child: Container(
                width: 36,
                height: 4,
                margin: const EdgeInsets.only(bottom: 16),
                decoration: BoxDecoration(
                    color: C.border2, borderRadius: BorderRadius.circular(2)),
              ),
            ),
            Text(c.user,
                style:
                    const TextStyle(fontSize: 17, fontWeight: FontWeight.w700)),
            Text(
              [
                c.emp?.subtitle ?? '',
                '${c.selWhName} · ${loc.t('ประตู')} ${c.gate}'
              ].where((s) => s.isNotEmpty).join(' · '),
              style: TextStyle(fontSize: 12.5, color: C.muted),
            ),
            const SizedBox(height: 16),
            _SheetAction(
              icon: Icons.swap_horiz,
              label: loc.t('เปลี่ยนคน / จบงาน'),
              sub: loc.t('กลับไปหน้ายิงบัตร — เครื่องยังประจำประตูเดิม'),
              onTap: () {
                Navigator.of(sheetCtx).pop();
                c.lock();
              },
            ),
            if (c.canScan) ...[
              const SizedBox(height: 10),
              _SheetAction(
                icon: Icons.sync_alt,
                label: loc.t('เปลี่ยนคลัง/ประตู'),
                sub: loc.t('เลือกจุดทำงานใหม่สำหรับกะนี้'),
                onTap: () {
                  Navigator.of(sheetCtx).pop();
                  c.reselectPost();
                },
              ),
            ],
          ],
        ),
      ),
    ),
  );
}

class _WhPickTile extends StatelessWidget {
  final String name;
  final VoidCallback onTap;
  final String? tag;
  final IconData? icon;
  const _WhPickTile(
      {required this.name, required this.onTap, this.tag, this.icon});
  @override
  Widget build(BuildContext context) {
    final highlighted = tag != null;
    return Material(
      color: highlighted ? C.ink : C.neutralBg,
      borderRadius: BorderRadius.circular(14),
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 14),
          child: Row(
            children: [
              if (icon != null) ...[
                Icon(icon, size: 19, color: highlighted ? C.lime : C.ink2),
                const SizedBox(width: 11),
              ],
              Expanded(
                child: Text(name,
                    style: TextStyle(
                        fontSize: 15.5,
                        fontWeight: FontWeight.w600,
                        color: highlighted ? C.onInk : null)),
              ),
              if (tag != null) ...[
                Pill(
                  tag!,
                  // The highlighted tile flips between a light surface in
                  // dark mode and a dark surface in light mode. Use the
                  // matching high-contrast lime tone for the "ล่าสุด" badge.
                  color: C.isDark ? C.limeDeep : C.lime,
                  bg: C.onInk.withValues(alpha: 0.14),
                ),
                const SizedBox(width: 8),
              ],
              Icon(Icons.chevron_right,
                  size: 20,
                  color:
                      highlighted ? C.onInk.withValues(alpha: 0.5) : C.chevron),
            ],
          ),
        ),
      ),
    );
  }
}

class _GatePickChip extends StatelessWidget {
  final String label;
  final String type;
  final VoidCallback onTap;
  const _GatePickChip(
      {required this.label, required this.type, required this.onTap});

  // ขาเข้า/ขาออก ต้องเป็นสีตรงข้ามกันชัดเจน (เขียว vs แดง) ส่วนไม้ tone อ่อนของ
  // C.lime/C.orange ที่ใช้ในการ์ดเมนูหลักไม่ต่างกันพอเมื่อโชว์เป็น label เล็กๆ
  static const _inColor = Color(0xFF1E8E3E);
  static const _outColor = Color(0xFFD93025);

  // 'in' | 'out' | 'both' -> spans สีตรงข้ามกัน; 'both' โชว์ทั้งสองคำต่อกัน
  List<TextSpan> _typeSpans(LocaleController loc) {
    const style = TextStyle(fontSize: 11, fontWeight: FontWeight.w700);
    final inSpan =
        TextSpan(text: loc.t('เข้า'), style: style.copyWith(color: _inColor));
    final outSpan =
        TextSpan(text: loc.t('ออก'), style: style.copyWith(color: _outColor));
    return switch (type) {
      'in' => [inSpan],
      'out' => [outSpan],
      _ => [
          inSpan,
          TextSpan(text: '·', style: TextStyle(fontSize: 11, color: C.border2)),
          outSpan
        ],
    };
  }

  @override
  Widget build(BuildContext context) {
    final loc = context.watch<LocaleController>();
    return Material(
      color: C.neutralBg,
      borderRadius: BorderRadius.circular(13),
      child: InkWell(
        borderRadius: BorderRadius.circular(13),
        onTap: onTap,
        child: Container(
          constraints: const BoxConstraints(minWidth: 64),
          padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 11),
          alignment: Alignment.center,
          decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(13),
              border: Border.all(color: C.border2)),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text('${loc.t('ประตู')} $label',
                  style: const TextStyle(
                      fontSize: 15, fontWeight: FontWeight.w700)),
              const SizedBox(height: 2),
              Text.rich(TextSpan(children: _typeSpans(loc))),
            ],
          ),
        ),
      ),
    );
  }
}

class _SheetAction extends StatelessWidget {
  final IconData icon;
  final String label, sub;
  final VoidCallback onTap;
  const _SheetAction(
      {required this.icon,
      required this.label,
      required this.sub,
      required this.onTap});

  @override
  Widget build(BuildContext context) {
    return Material(
      color: C.neutralBg,
      borderRadius: BorderRadius.circular(15),
      child: InkWell(
        borderRadius: BorderRadius.circular(15),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 13),
          child: Row(
            children: [
              Icon(icon, size: 21, color: C.ink2),
              const SizedBox(width: 13),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(label,
                        style: const TextStyle(
                            fontSize: 15, fontWeight: FontWeight.w600)),
                    Text(sub, style: TextStyle(fontSize: 12, color: C.muted)),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Neutral inline note — context the operator should see but not act on.
class _Note extends StatelessWidget {
  final String text;
  const _Note(this.text);
  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
        decoration: BoxDecoration(
          color: C.neutralBg,
          borderRadius: BorderRadius.circular(13),
          border: Border.all(color: C.border),
        ),
        child: Text(text,
            style: TextStyle(fontSize: 12.5, color: C.ink3, height: 1.4)),
      );
}

String _gateDirSuffix(String dir, LocaleController loc) {
  switch (dir) {
    case 'in':
      return ' (${loc.t('เข้า')})';
    case 'out':
      return ' (${loc.t('ออก')})';
    default:
      return '';
  }
}

class _Stat extends StatelessWidget {
  final String value, label;
  final Color? valueColor;
  final VoidCallback? onTap;
  const _Stat(
      {required this.value, required this.label, this.valueColor, this.onTap});
  @override
  Widget build(BuildContext context) {
    return Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: onTap,
        child: Panel(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 13),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(value,
                  style: TextStyle(
                      fontSize: 26,
                      fontWeight: FontWeight.w700,
                      letterSpacing: -0.6,
                      color: valueColor ?? C.ink,
                      fontFeatures: const [FontFeature.tabularFigures()])),
              Text(label,
                  style: TextStyle(
                      fontSize: 11,
                      color: C.muted,
                      fontWeight: FontWeight.w500)),
            ],
          ),
        ),
      ),
    );
  }
}

class _TodayStat extends StatelessWidget {
  final int inN, outN;
  final VoidCallback? onTap;
  const _TodayStat({required this.inN, required this.outN, this.onTap});
  @override
  Widget build(BuildContext context) {
    final loc = context.watch<LocaleController>();
    return Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: onTap,
        child: Panel(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 13),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              const SizedBox(height: 5),
              Text(loc.t('วันนี้'),
                  style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                      color: C.ink2,
                      height: 1.35)),
              Text('↓$inN · ↑$outN',
                  style: TextStyle(
                      fontSize: 13,
                      color: C.muted,
                      fontWeight: FontWeight.w500)),
            ],
          ),
        ),
      ),
    );
  }
}

/// One of the 6 primary-menu buttons. Fixed 72dp tall — inside the 64-80dp
/// touch-target range a scanner-gun grip (thick gloves, one-handed use,
/// walking) actually needs, not the ~48dp a phone-held-in-two-hands app can
/// get away with — and a coloured number badge on the left matching
/// HomeScreen's number-key bindings (press "1"-"6" to jump here without
/// touching the screen at all).
class _MenuTile extends StatelessWidget {
  final int number;
  final IconData icon;
  final Color color;
  final Color bg;
  final String title;
  final String sub;
  final VoidCallback onTap;
  const _MenuTile({
    required this.number,
    required this.icon,
    required this.color,
    required this.bg,
    required this.title,
    required this.sub,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final lowPower = context.select<AppController, bool>((c) => c.lowPowerMode);
    return Material(
      color: C.surface,
      borderRadius: BorderRadius.circular(18),
      child: InkWell(
        borderRadius: BorderRadius.circular(18),
        onTap: onTap,
        child: Container(
          constraints: const BoxConstraints(minHeight: 72),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(18),
            border: Border.all(color: C.border),
            boxShadow: lowPower
                ? null
                : [
                    BoxShadow(
                        color: Colors.black.withValues(alpha: 0.05),
                        blurRadius: 14,
                        offset: const Offset(0, 4))
                  ],
          ),
          child: Row(
            children: [
              // Number badge — same colour family as the icon tile, one
              // step lighter, so the digit reads as "part of this button"
              // rather than a separate decoration.
              SizedBox(
                width: 22,
                child: Text('$number',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w800,
                        color: color.withValues(alpha: 0.55))),
              ),
              const SizedBox(width: 8),
              Container(
                width: 48,
                height: 48,
                decoration: BoxDecoration(
                    color: bg, borderRadius: BorderRadius.circular(14)),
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
                            fontSize: 17, fontWeight: FontWeight.w700)),
                    Text(sub,
                        style: TextStyle(
                            fontSize: 12, color: C.muted, letterSpacing: 0.2)),
                  ],
                ),
              ),
              Icon(Icons.chevron_right, color: C.chevron, size: 22),
            ],
          ),
        ),
      ),
    );
  }
}

class _OutboxBanner extends StatelessWidget {
  final int count;
  final VoidCallback onSync;
  const _OutboxBanner({required this.count, required this.onSync});
  @override
  Widget build(BuildContext context) {
    final loc = context.watch<LocaleController>();
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 13),
      decoration: BoxDecoration(
        color: C.neutralBg,
        borderRadius: BorderRadius.circular(15),
        border: Border.all(color: C.border2),
      ),
      child: Row(
        children: [
          Container(
            width: 34,
            height: 34,
            decoration: BoxDecoration(
                color: C.orange, borderRadius: BorderRadius.circular(10)),
            alignment: Alignment.center,
            child: Text('$count',
                style: TextStyle(
                    color: C.onInk,
                    fontWeight: FontWeight.w700,
                    fontSize: 14,
                    fontFeatures: [FontFeature.tabularFigures()])),
          ),
          const SizedBox(width: 11),
          Expanded(
            child: Text(
                loc.t(
                    'รายการค้าง sync (ออฟไลน์) — จะส่งเข้าระบบเมื่อกลับมาออนไลน์'),
                style: TextStyle(
                    fontSize: 12.5,
                    color: C.ink3,
                    height: 1.4,
                    fontWeight: FontWeight.w500)),
          ),
          const SizedBox(width: 8),
          FilledButton(
            onPressed: onSync,
            style: FilledButton.styleFrom(
              backgroundColor: C.ink,
              padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 8),
              shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10)),
              minimumSize: Size.zero,
            ),
            child: const Text('Sync',
                style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600)),
          ),
        ],
      ),
    );
  }
}
