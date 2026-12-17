#!/usr/bin/env node
/**
 * Load the same mock warehouse sample that legacy.html seedDemo() creates
 * into a running backend via PUT /api/state.
 */
const API = process.env.BACKEND_URL || 'http://127.0.0.1:4000';
const USER = process.env.SEED_ADMIN_USERNAME || 'admin';
const PASS = process.env.SEED_ADMIN_PASSWORD || 'admin123';

function pad(n, w = 2) {
  return String(n).padStart(w, '0');
}
function iso(d) {
  return new Date(d).toISOString();
}
function ago(days) {
  return iso(Date.now() - days * 86400000);
}
function ddmmyyyy(d) {
  const x = new Date(d);
  return `${pad(x.getDate())}/${pad(x.getMonth() + 1)}/${x.getFullYear()}`;
}
function custDueTs(custId, fromIso) {
  const cust = {
    'CUST-01': 15,
    'CUST-02': -5,
    'CUST-03': 30,
  };
  const days = cust[custId] ?? 15;
  return iso(new Date(fromIso).getTime() + days * 86400000);
}
function mkLoc(wh, daysAgo) {
  const zones = ['A', 'B', 'C', 'D'];
  return {
    wh,
    zone: zones[Math.floor(Math.random() * zones.length)],
    rack: `R-${pad(1 + Math.floor(Math.random() * 8))}`,
    shelf: String(1 + Math.floor(Math.random() * 4)),
    slot: pad(1 + Math.floor(Math.random() * 12)),
    gate: null,
    ts: ago(daysAgo),
  };
}
function locCode(l) {
  if (!l?.zone && !l?.rack) return null;
  return `${l.zone || ''}-${l.rack || ''}-${l.shelf || ''}-${l.slot || ''}`;
}

function buildDemoState() {
  const S = {
    boxes: {},
    customers: {},
    boxtypes: {},
    warehouses: {},
    gates: {},
    events: [],
    cfg: { agingDays: 15, boxValue: 450, lostMode: 'manual' },
    seq: { do: 0, emp: 0 },
    inventory: {},
    auditLog: [],
    vehicles: {},
    putaway: {},
    doRecords: {},
    employees: {},
    locations: {},
  };

  [
    ['WH-1', 'คลัง 1 — บางปู', 1, 5],
    ['WH-2', 'คลัง 2 — ลาดกระบัง', 6, 10],
    ['WH-3', 'คลัง 3 — รังสิต', 11, 15],
    ['WH-4', 'คลัง 4 — บางนา', 16, 20],
  ].forEach(([id, name, from, to]) => {
    const gates = [];
    for (let g = from; g <= to; g++) gates.push(g);
    S.warehouses[id] = { id, name, gates };
  });
  Object.values(S.warehouses).forEach((w) => {
    (w.gates || []).forEach((g) => {
      S.gates[g] = w.id;
    });
  });

  [
    ['CUST-01', 'บจก. เอเชีย ฟู้ดส์', 'นิคมฯ บางปู', '02-111-2222', 15],
    ['CUST-02', 'บจก. ปลายทางโลจิสติกส์', 'ลาดกระบัง', '02-333-4444', -5],
    ['CUST-03', 'ห้างค้าปลีกกรุงเทพ', 'รามอินทรา', '02-555-6666', 30],
  ].forEach(([id, name, addr, contact, offset]) => {
    S.customers[id] = {
      id,
      name,
      addr,
      contact,
      returnDate: ddmmyyyy(Date.now() + offset * 86400000),
      returnDays: offset,
    };
  });

  const types = [
    ['BT-CRT', 'ลังพลาสติก 60L', 450, '600x400x320', 'CRT'],
    ['BT-TOTE', 'กล่องโทเทอ 30L', 320, '400x300x280', 'TOTE'],
    ['BT-PLT', 'พาเลทบ็อกซ์', 1850, '1100x1100x760', 'PLT'],
  ];
  types.forEach(([id, name, value, dim]) => {
    S.boxtypes[id] = { id, name, unit: 'ใบ', value, dim };
  });

  const plates = ['82-1234 กทม', '70-5678 สป', '55-9012 ปท', 'กง-4444 นบ', '63-7890 ชบ'];
  const drivers = ['นายสมชาย ใจดี', 'นายวิชัย ขยัน', 'นายมานพ ตรงเวลา', 'นายธนา รวดเร็ว', 'นส.กนกวรรณ ขยัน'];
  const recorders = ['สมศรี', 'วิไล', 'อนันต์', 'ปริม', 'admin'];
  const whs = ['WH-1', 'WH-2', 'WH-3', 'WH-4'];

  types.forEach((t, ti) => {
    const pre = `${t[4]}-`;

    const tag1 = `${pre}${pad(1)}`;
    const wh1 = whs[ti];
    const loc1 = mkLoc(wh1, 30);
    S.boxes[tag1] = {
      tag: tag1, type: t[0], value: t[2], status: 'warehouse', cycles: 0, customer: '', do: '', po: '',
      outGate: null, outWh: '', outAt: null, dueAt: null, location: loc1, lastSeenAt: ago(30), labeled: true,
      history: [{ dir: 'reg', ts: ago(35), wh: wh1, loc: null, recorder: recorders[ti] }],
    };

    S.seq.do++;
    const doNo2 = `DO-${pad(S.seq.do, 4)}`;
    const po2 = `PO-2026-${pad(ti * 10 + 2, 3)}`;
    const tag2 = `${pre}${pad(2)}`;
    const wh2 = whs[(ti + 1) % 4];
    const loc2 = mkLoc(wh2, 60);
    const cust2 = 'CUST-01';
    const pl2 = plates[ti];
    const dr2 = drivers[ti];
    S.boxes[tag2] = {
      tag: tag2, type: t[0], value: t[2], status: 'out', cycles: 1, customer: cust2, do: doNo2, po: po2,
      outGate: ti * 5 + 1, outWh: wh2, outAt: ago(0), dueAt: custDueTs(cust2, ago(0)), lastSeenAt: ago(0), labeled: true,
      history: [
        { dir: 'reg', ts: ago(60), wh: wh2, loc: null, recorder: recorders[0] },
        { dir: 'in', ts: ago(30), wh: wh2, loc: loc2, plate: pl2, driver: dr2, recorder: recorders[0], po: `PO-2025-${pad(ti + 1, 3)}` },
        { dir: 'out', ts: ago(0), do: doNo2, po: po2, customer: cust2, gate: ti * 5 + 1, wh: wh2, plate: pl2, driver: dr2, recorder: recorders[1], dueAt: custDueTs(cust2, ago(0)) },
      ],
    };
    S.events.push({ ts: ago(30), dir: 'in', tag: tag2, type: t[0], customer: '', gate: ti * 5 + 1, wh: wh2, plate: pl2, driver: dr2, recorder: recorders[0] });
    S.events.push({ ts: ago(0), dir: 'out', tag: tag2, type: t[0], do: doNo2, po: po2, customer: cust2, gate: ti * 5 + 1, wh: wh2, plate: pl2, driver: dr2, recorder: recorders[1] });

    S.seq.do++;
    const doNo3 = `DO-${pad(S.seq.do, 4)}`;
    const po3 = `PO-2026-${pad(ti * 10 + 3, 3)}`;
    const tag3 = `${pre}${pad(3)}`;
    const wh3 = whs[(ti + 2) % 4];
    const cust3 = ti === 0 ? 'CUST-02' : 'CUST-01';
    const pl3 = plates[(ti + 1) % 5];
    const dr3 = drivers[(ti + 1) % 5];
    S.boxes[tag3] = {
      tag: tag3, type: t[0], value: t[2], status: 'out', cycles: 0, customer: cust3, do: doNo3, po: po3,
      outGate: ti * 5 + 2, outWh: wh3, outAt: ago(12), dueAt: custDueTs(cust3, ago(12)), lastSeenAt: ago(12), labeled: true,
      history: [
        { dir: 'reg', ts: ago(20), wh: wh3, loc: null, recorder: recorders[2] },
        { dir: 'out', ts: ago(12), do: doNo3, po: po3, customer: cust3, gate: ti * 5 + 2, wh: wh3, plate: pl3, driver: dr3, recorder: recorders[2], dueAt: custDueTs(cust3, ago(12)) },
      ],
    };
    S.events.push({ ts: ago(12), dir: 'out', tag: tag3, type: t[0], do: doNo3, po: po3, customer: cust3, gate: ti * 5 + 2, wh: wh3, plate: pl3, driver: dr3, recorder: recorders[2] });

    S.seq.do++;
    const doNo4 = `DO-${pad(S.seq.do, 4)}`;
    const po4 = `PO-2026-${pad(ti * 10 + 4, 3)}`;
    const tag4 = `${pre}${pad(4)}`;
    const wh4 = whs[(ti + 3) % 4];
    const loc4 = mkLoc(wh4, 0);
    const cust4 = 'CUST-03';
    const pl4 = plates[(ti + 2) % 5];
    const dr4 = drivers[(ti + 2) % 5];
    S.boxes[tag4] = {
      tag: tag4, type: t[0], value: t[2], status: 'warehouse', cycles: 2, customer: '', do: '', po: '',
      outGate: null, outWh: '', outAt: null, dueAt: null, location: loc4, lastSeenAt: ago(0), labeled: true,
      history: [
        { dir: 'reg', ts: ago(50), wh: wh4, loc: null, recorder: recorders[3] },
        { dir: 'out', ts: ago(40), do: 'DO-0000', po: 'PO-2025-888', customer: cust4, gate: ti * 5 + 3, wh: wh4, plate: pl4, driver: dr4, recorder: recorders[3] },
        { dir: 'in', ts: ago(25), wh: wh4, loc: mkLoc(wh4, 25), plate: pl4, driver: dr4, recorder: recorders[3], po: 'PO-2025-888' },
        { dir: 'out', ts: ago(15), do: doNo4, po: po4, customer: cust4, gate: ti * 5 + 3, wh: wh4, plate: pl4, driver: dr4, recorder: recorders[4], dueAt: custDueTs(cust4, ago(15)) },
        { dir: 'in', ts: ago(0), wh: wh4, loc: loc4, plate: pl4, driver: dr4, recorder: recorders[4], po: po4 },
      ],
    };
    S.events.push({ ts: ago(40), dir: 'out', tag: tag4, type: t[0], do: 'DO-0000', po: 'PO-2025-888', customer: cust4, gate: ti * 5 + 3, wh: wh4, plate: pl4, driver: dr4, recorder: recorders[3] });
    S.events.push({ ts: ago(25), dir: 'in', tag: tag4, type: t[0], customer: cust4, gate: ti * 5 + 3, wh: wh4, plate: pl4, driver: dr4, recorder: recorders[3] });
    S.events.push({ ts: ago(15), dir: 'out', tag: tag4, type: t[0], do: doNo4, po: po4, customer: cust4, gate: ti * 5 + 3, wh: wh4, plate: pl4, driver: dr4, recorder: recorders[4] });
    S.events.push({ ts: ago(0), dir: 'in', tag: tag4, type: t[0], customer: cust4, gate: ti * 5 + 3, wh: wh4, plate: pl4, driver: dr4, recorder: recorders[4] });

    const tag5 = `${pre}${pad(5)}`;
    const wh5 = whs[ti];
    S.boxes[tag5] = {
      tag: tag5, type: t[0], value: t[2], status: 'lost', cycles: 1, customer: 'CUST-01', do: 'DO-LOST', po: 'PO-2025-LOST',
      outGate: ti * 5 + 4, outWh: wh5, outAt: ago(60), dueAt: custDueTs('CUST-01', ago(60)), lastSeenAt: ago(60), lostAt: ago(10), lostReason: 'manual', labeled: true,
      history: [
        { dir: 'reg', ts: ago(70), wh: wh5, loc: null, recorder: recorders[0] },
        { dir: 'out', ts: ago(60), do: 'DO-LOST', po: 'PO-2025-LOST', customer: 'CUST-01', gate: ti * 5 + 4, wh: wh5, plate: plates[4], driver: drivers[4], recorder: recorders[0] },
        { dir: 'in', ts: ago(45), wh: wh5, loc: mkLoc(wh5, 45), plate: plates[4], driver: drivers[4], recorder: recorders[1], po: 'PO-2025-LOST' },
        { dir: 'out', ts: ago(40), do: 'DO-LOST', po: 'PO-2025-LOST', customer: 'CUST-01', gate: ti * 5 + 4, wh: wh5, plate: plates[4], driver: drivers[4], recorder: recorders[1] },
        { dir: 'lost', ts: ago(10), customer: 'CUST-01', do: 'DO-LOST', reason: 'ตีสูญหาย (ดำเนินการเอง) — ค้นหาไม่พบ' },
      ],
    };
  });

  const invItems = [
    { code: 'SKU-CRT-60', name: 'ลังพลาสติก 60L (Stock)', category: 'บรรจุภัณฑ์', qty: 120, unit: 'ใบ', wh: 'WH-1', loc: 'โซน A · R-01', price: 450, note: 'Stock สำรอง', updatedBy: 'สมศรี' },
    { code: 'SKU-TOTE-30', name: 'กล่องโทเทอ 30L (Stock)', category: 'บรรจุภัณฑ์', qty: 85, unit: 'ใบ', wh: 'WH-2', loc: 'โซน B · R-03', price: 320, note: 'ตรวจนับล่าสุด มิ.ย.', updatedBy: 'วิไล' },
    { code: 'SKU-PLT-XX', name: 'พาเลทบ็อกซ์ (Stock)', category: 'บรรจุภัณฑ์', qty: 30, unit: 'ใบ', wh: 'WH-3', loc: 'โซน C · R-07', price: 1850, note: '', updatedBy: 'อนันต์' },
    { code: 'SKU-WRAP', name: 'ฟิล์มยืด Stretch Wrap', category: 'วัสดุห่อ', qty: 200, unit: 'ม้วน', wh: 'WH-1', loc: 'โซน D · R-02', price: 85, note: 'สั่งซื้อทุก 2 เดือน', updatedBy: 'ปริม' },
    { code: 'SKU-STRAP', name: 'เชือกรัดพาเลท', category: 'วัสดุห่อ', qty: 50, unit: 'ม้วน', wh: 'WH-1', loc: 'โซน D · R-02', price: 120, note: '', updatedBy: 'admin' },
    { code: 'SKU-LABEL', name: 'สติ๊กเกอร์ บาร์โค้ด', category: 'อุปกรณ์ RFID', qty: 500, unit: 'แผ่น', wh: 'WH-1', loc: 'โซน A · R-04', price: 25, note: 'สต็อกต่ำ — สั่งเพิ่ม', updatedBy: 'สมศรี' },
    { code: 'SKU-PALLET', name: 'พาเลทไม้มาตรฐาน 1.1×1.1 ม.', category: 'อุปกรณ์คลัง', qty: 45, unit: 'แผ่น', wh: 'WH-2', loc: 'โซน A · R-08', price: 350, note: 'ชำรุด 3 แผ่น', updatedBy: 'วิไล' },
    { code: 'SKU-FOAM', name: 'โฟมกันกระแทก', category: 'วัสดุห่อ', qty: 300, unit: 'แผ่น', wh: 'WH-3', loc: 'โซน B · R-05', price: 18, note: '', updatedBy: 'อนันต์' },
  ];
  const invNow = Date.now();
  invItems.forEach((it, i) => {
    S.inventory[it.code] = { ...it, updatedAt: iso(invNow - (i * 3 + 1) * 86400000 * 2) };
  });

  const auditMock = [
    { action: 'CREATE', recorder: 'สมศรี', itemId: 'SKU-CRT-60', itemName: 'ลังพลาสติก 60L (Stock)', before: '', after: '{"code":"SKU-CRT-60","qty":120,"price":450}', daysAgo: 16 },
    { action: 'CREATE', recorder: 'วิไล', itemId: 'SKU-TOTE-30', itemName: 'กล่องโทเทอ 30L (Stock)', before: '', after: '{"code":"SKU-TOTE-30","qty":85,"price":320}', daysAgo: 15 },
    { action: 'CREATE', recorder: 'อนันต์', itemId: 'SKU-PLT-XX', itemName: 'พาเลทบ็อกซ์ (Stock)', before: '', after: '{"code":"SKU-PLT-XX","qty":30,"price":1850}', daysAgo: 14 },
    { action: 'UPDATE', recorder: 'สมศรี', itemId: 'SKU-CRT-60', itemName: 'ลังพลาสติก 60L (Stock)', before: '{"qty":100}', after: '{"qty":120,"note":"Stock สำรอง"}', daysAgo: 10 },
    { action: 'CREATE', recorder: 'ปริม', itemId: 'SKU-WRAP', itemName: 'ฟิล์มยืด Stretch Wrap', before: '', after: '{"qty":200,"price":85}', daysAgo: 9 },
    { action: 'CREATE', recorder: 'admin', itemId: 'SKU-STRAP', itemName: 'เชือกรัดพาเลท', before: '', after: '{"qty":50,"price":120}', daysAgo: 8 },
    { action: 'UPDATE', recorder: 'วิไล', itemId: 'SKU-TOTE-30', itemName: 'กล่องโทเทอ 30L (Stock)', before: '{"qty":100}', after: '{"qty":85,"note":"ตรวจนับล่าสุด มิ.ย."}', daysAgo: 7 },
    { action: 'CREATE', recorder: 'สมศรี', itemId: 'SKU-LABEL', itemName: 'สติ๊กเกอร์ บาร์โค้ด', before: '', after: '{"qty":500,"price":25}', daysAgo: 6 },
    { action: 'DELETE', recorder: 'admin', itemId: 'SKU-OLD-001', itemName: 'กล่องกระดาษเก่า', before: '{"qty":10,"price":50}', after: '', daysAgo: 5 },
    { action: 'CREATE', recorder: 'วิไล', itemId: 'SKU-PALLET', itemName: 'พาเลทไม้มาตรฐาน', before: '', after: '{"qty":45,"price":350}', daysAgo: 4 },
    { action: 'CREATE', recorder: 'อนันต์', itemId: 'SKU-FOAM', itemName: 'โฟมกันกระแทก', before: '', after: '{"qty":300,"price":18}', daysAgo: 3 },
    { action: 'UPDATE', recorder: 'ปริม', itemId: 'SKU-PALLET', itemName: 'พาเลทไม้มาตรฐาน', before: '{"note":""}', after: '{"note":"ชำรุด 3 แผ่น"}', daysAgo: 2 },
    { action: 'GATE_OUT', recorder: 'สมศรี', itemId: 'CRT-02', itemName: 'ลังพลาสติก 60L', before: '', after: '{"po":"PO-2026-002","customer":"บจก. เอเชีย ฟู้ดส์","plate":"82-1234 กทม","driver":"นายสมชาย ใจดี"}', daysAgo: 5 },
    { action: 'GATE_OUT', recorder: 'วิไล', itemId: 'TOTE-02', itemName: 'กล่องโทเทอ 30L', before: '', after: '{"po":"PO-2026-012","customer":"บจก. เอเชีย ฟู้ดส์","plate":"70-5678 สป"}', daysAgo: 5 },
    { action: 'GATE_OUT', recorder: 'อนันต์', itemId: 'PLT-02', itemName: 'พาเลทบ็อกซ์', before: '', after: '{"po":"PO-2026-022","customer":"บจก. เอเชีย ฟู้ดส์","plate":"55-9012 ปท"}', daysAgo: 5 },
    { action: 'GATE_IN', recorder: 'สมศรี', itemId: 'CRT-04', itemName: 'ลังพลาสติก 60L', before: '', after: '{"gate":3,"wh":"คลัง 4 — บางนา"}', daysAgo: 3 },
    { action: 'GATE_IN', recorder: 'วิไล', itemId: 'TOTE-04', itemName: 'กล่องโทเทอ 30L', before: '', after: '{"gate":8,"wh":"คลัง 2 — ลาดกระบัง"}', daysAgo: 3 },
    { action: 'GATE_IN', recorder: 'ปริม', itemId: 'PLT-04', itemName: 'พาเลทบ็อกซ์', before: '', after: '{"gate":13,"wh":"คลัง 3 — รังสิต"}', daysAgo: 3 },
    { action: 'UPDATE', recorder: 'admin', itemId: 'SKU-LABEL', itemName: 'สติ๊กเกอร์ บาร์โค้ด', before: '{"qty":500}', after: '{"qty":450,"note":"สต็อกต่ำ — สั่งเพิ่ม"}', daysAgo: 1 },
  ];
  auditMock.forEach((e) => {
    S.auditLog.unshift({
      ts: ago(e.daysAgo),
      action: e.action,
      recorder: e.recorder,
      itemId: e.itemId,
      itemName: e.itemName,
      before: e.before,
      after: e.after,
    });
  });

  Object.values(S.boxes).forEach((b) => {
    if (b.status !== 'warehouse') return;
    const l = b.location;
    if (!l || (!l.zone && !l.rack)) return;
    const code = locCode(l);
    if (!code || S.locations[code]) return;
    S.locations[code] = {
      code,
      wh: l.wh || '',
      zone: l.zone || '',
      rack: l.rack || '',
      shelf: String(l.shelf || ''),
      slot: l.slot ? pad(Number(l.slot) || 0) : '',
      type: '',
      note: '',
    };
  });

  // At least one active admin employee so legacy.html skips the
  // "ลงทะเบียนผู้ใช้งานคนแรก" blocking modal on first load.
  S.employees['EMP-0001'] = {
    id: 'EMP-0001',
    name: 'ผู้ดูแลระบบ',
    role: 'ผู้ดูแลระบบ',
    dept: 'IT',
    wh: 'WH-1',
    phone: '0812345678',
    email: 'admin@example.com',
    startDate: '',
    scanCode: 'EMP-0001',
    access: 'admin',
    status: 'active',
  };
  S.seq.emp = 1;

  S.events.sort((a, b) => new Date(a.ts) - new Date(b.ts));
  return S;
}

async function main() {
  const login = await fetch(`${API}/api/auth/login`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ username: USER, password: PASS }),
  });
  if (!login.ok) {
    throw new Error(`login failed: ${login.status} ${await login.text()}`);
  }
  const { token } = await login.json();
  const state = buildDemoState();
  const put = await fetch(`${API}/api/state`, {
    method: 'PUT',
    headers: {
      'Content-Type': 'application/json',
      Authorization: `Bearer ${token}`,
    },
    body: JSON.stringify(state),
  });
  if (!put.ok) {
    throw new Error(`PUT /api/state failed: ${put.status} ${await put.text()}`);
  }
  const get = await fetch(`${API}/api/state`, {
    headers: { Authorization: `Bearer ${token}` },
  });
  const saved = await get.json();
  const boxCount = Object.keys(saved.boxes || {}).length;
  const invCount = Object.keys(saved.inventory || {}).length;
  const whCount = Object.keys(saved.warehouses || {}).length;
  console.log(`[seed-demo] ok — boxes=${boxCount} inventory=${invCount} warehouses=${whCount}`);
}

main().catch((err) => {
  console.error('[seed-demo] failed:', err);
  process.exit(1);
});
