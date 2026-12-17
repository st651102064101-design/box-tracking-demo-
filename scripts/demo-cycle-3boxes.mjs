#!/usr/bin/env node
/**
 * Mock cycle for self-recording
 *
 * Every 5s flips the same 3 non-pallet boxes via PUT /api/state:
 *
 * คลังกล่อง
 *   OUT → ออกไปแล้ว · ลูกค้า · วันส่ง (≈5 วันก่อน) · วันที่ต้องคืน
 *   IN  → พร้อมส่งออก · จุดพัก · วันรับ (≈เมื่อวาน)
 *
 * ภาพรวม (รายงาน)
 *   พร้อมส่งออก (kInNow) ↔ อยู่กับลูกค้า (kOutNow) สลับตามสถานะ 3 กล่อง
 *   วันนี้·ขาเข้า (kInToday) ↔ วันนี้·ขาออก (kOutToday) สลับด้วย S.events
 *   (ล้าง event demo เก่า แล้วใส่ 3 เหตุการณ์ทิศทางปัจจุบันเวลา “ตอนนี้”)
 *
 * UI tips:
 *   คลังกล่อง → รายใบ → ทั้งหมด → chips CRT-01, CRT-02, TOTE-01
 *   ภาพรวม → ดูการ์ด สถานะกล่องตอนนี้ + ความเคลื่อนไหว
 *
 * Env: API_URL, INTERVAL, DEMO_USER, DEMO_PASS
 */
import { setTimeout as sleep } from 'timers/promises';

const API = process.env.API_URL || 'http://127.0.0.1:4000';
const INTERVAL = Number(process.env.INTERVAL || 5000);
const USER = process.env.DEMO_USER || 'admin';
const PASS = process.env.DEMO_PASS || 'admin123';

/** Non-pallet only: ลังพลาสติก + กล่องโทเทอ */
const TAGS = ['CRT-01', 'TOTE-01', 'CRT-02'];
const CUSTOMER = 'CUST-01';
const GATE_OUT = 1;
const GATE_IN = 6;
const WH = 'WH-2';
const RETURN_DAYS = 15;
const CUST_NAME = 'บจก. เอเชีย ฟู้ดส์';

const STAGING_LOC = {
  wh: WH,
  zone: 'จุดพัก',
  rack: 'STG-01',
  shelf: '',
  slot: '',
  gate: null,
};

function pad(n, w = 2) {
  return String(n).padStart(w, '0');
}

function atDaysAgo(daysAgo, hour, minute, second = 0) {
  const d = new Date();
  d.setDate(d.getDate() - daysAgo);
  d.setHours(hour, minute, second, 0);
  return d.toISOString();
}

function ddmmyyyy(iso) {
  const d = new Date(iso);
  return `${pad(d.getDate())}/${pad(d.getMonth() + 1)}/${d.getFullYear()}`;
}

function isDemoEvent(e) {
  if (!e || typeof e !== 'object') return false;
  const rec = e.recorder || '';
  const doNo = String(e.do || '');
  return (
    rec === 'demo-cycle' ||
    doNo.startsWith('DO-DEMO') ||
    doNo.startsWith('DO-CYCLE') ||
    doNo.startsWith('DO-5OUT') ||
    doNo.startsWith('DO-RESET') ||
    e._demoCycle === true
  );
}

async function login() {
  const res = await fetch(`${API}/api/auth/login`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ username: USER, password: PASS }),
  });
  if (!res.ok) throw new Error(`login ${res.status}`);
  const j = await res.json();
  if (!j.token) throw new Error('login: no token');
  return j.token;
}

async function getState(tok) {
  const res = await fetch(`${API}/api/state`, {
    headers: { Authorization: `Bearer ${tok}` },
  });
  if (!res.ok) throw new Error(`GET state ${res.status}`);
  return res.json();
}

async function putState(tok, state) {
  const res = await fetch(`${API}/api/state`, {
    method: 'PUT',
    headers: {
      'Content-Type': 'application/json',
      Authorization: `Bearer ${tok}`,
    },
    body: JSON.stringify(state),
  });
  const text = await res.text();
  if (!res.ok) throw new Error(`PUT state ${res.status} ${text.slice(0, 240)}`);
  try { return JSON.parse(text); } catch { return { ok: true }; }
}

function boxMap(state) {
  const boxes = state.boxes;
  if (Array.isArray(boxes)) {
    const m = {};
    for (const b of boxes) m[b.tag] = b;
    return m;
  }
  return boxes || {};
}

function applyOut(box, index, cycle) {
  const outAt = atDaysAgo(5, 14, 20 + index * 3, cycle % 50);
  const dueMs = new Date(outAt).getTime() + RETURN_DAYS * 86400000;
  const dueAt = new Date(dueMs).toISOString();
  const dueDate = ddmmyyyy(dueAt);
  const doNo = `DO-DEMO-${cycle}`;

  const history = Array.isArray(box.history) ? box.history.filter((h) => h && h.recorder !== 'demo-cycle').slice(-4) : [];
  history.push({
    dir: 'out',
    ts: outAt,
    do: doNo,
    customer: CUSTOMER,
    gate: GATE_OUT,
    wh: WH,
    recorder: 'demo-cycle',
    dueAt,
    dueDate,
  });

  return {
    ...box,
    status: 'out',
    customer: CUSTOMER,
    do: doNo,
    po: '',
    outGate: GATE_OUT,
    outWh: WH,
    outAt,
    dueAt,
    dueDate,
    returnDays: RETURN_DAYS,
    lastSeenAt: outAt,
    plate: 'กท-2841',
    driver: 'สมชาย ใจดี',
    history,
  };
}

function applyIn(box, index, cycle) {
  const inAt = atDaysAgo(1, 9, 10 + index * 4, cycle % 50);
  const loc = { ...STAGING_LOC, ts: inAt };

  const history = Array.isArray(box.history) ? box.history.filter((h) => h && h.recorder !== 'demo-cycle').slice(-4) : [];
  history.push({
    dir: 'in',
    ts: inAt,
    gate: GATE_IN,
    wh: WH,
    recorder: 'demo-cycle',
    loc,
  });

  return {
    ...box,
    status: 'warehouse',
    customer: '',
    do: '',
    po: '',
    outGate: null,
    outWh: '',
    outAt: null,
    dueAt: null,
    dueDate: '',
    lastSeenAt: inAt,
    location: loc,
    plate: '',
    driver: '',
    history,
  };
}

/**
 * Overview movement cards count S.events.
 * Keep a small quiet baseline, then put ONLY the current phase's 3 gate
 * events at "now" so ขาเข้า / ขาออก visibly swap every cycle.
 */
function applyOverviewEvents(state, phase, cycle) {
  const now = new Date().toISOString();
  const prev = Array.isArray(state.events) ? state.events : [];
  // Drop demo spam AND prior gate in/out noise so overview ขาเข้า/ขาออก
  // literally swap 0↔3 every cycle (clear for recording).
  const baseline = prev.filter((e) => {
    if (isDemoEvent(e)) return false;
    const d = e && e.dir;
    return d && d !== 'in' && d !== 'in-new' && d !== 'out';
  }).slice(-20);

  const doNo = `DO-DEMO-${cycle}`;
  const demoEvents = TAGS.map((tag, i) => {
    const box = boxMap(state)[tag] || {};
    if (phase === 'out') {
      return {
        _demoCycle: true,
        ts: new Date(Date.now() - (TAGS.length - i) * 1000).toISOString(),
        dir: 'out',
        tag,
        type: box.type || '',
        do: doNo,
        customer: CUSTOMER,
        customerName: CUST_NAME,
        gate: GATE_OUT,
        wh: WH,
        recorder: 'demo-cycle',
        plate: 'กท-2841',
        driver: 'สมชาย ใจดี',
      };
    }
    return {
      _demoCycle: true,
      ts: new Date(Date.now() - (TAGS.length - i) * 1000).toISOString(),
      dir: 'in',
      tag,
      type: box.type || '',
      do: '',
      customer: '',
      customerName: '',
      gate: GATE_IN,
      wh: WH,
      recorder: 'demo-cycle',
      loc: { ...STAGING_LOC, ts: now },
    };
  });

  state.events = [...baseline, ...demoEvents];
  return {
    inCount: state.events.filter((e) => e.dir === 'in' || e.dir === 'in-new').length,
    outCount: state.events.filter((e) => e.dir === 'out').length,
  };
}

function applyPhase(state, phase, cycle) {
  const map = boxMap(state);
  const missing = TAGS.filter((t) => !map[t]);
  if (missing.length) throw new Error(`missing boxes: ${missing.join(', ')}`);

  TAGS.forEach((tag, i) => {
    map[tag] = phase === 'out' ? applyOut(map[tag], i, cycle) : applyIn(map[tag], i, cycle);
  });

  if (Array.isArray(state.boxes)) state.boxes = Object.values(map);
  else state.boxes = map;

  const move = applyOverviewEvents(state, phase, cycle);
  const all = Object.values(map);
  return {
    move,
    kInNow: all.filter((b) => b.status === 'warehouse').length,
    kOutNow: all.filter((b) => b.status === 'out').length,
  };
}

function stamp() {
  return new Date().toLocaleTimeString('th-TH', { hour12: false });
}

function summarizeBoxes(state, phase) {
  const map = boxMap(state);
  return TAGS.map((t) => {
    const b = map[t];
    if (phase === 'out') return `${t}: ส่ง ${b.outAt?.slice(0, 16)} ต้องคืน ${b.dueDate}`;
    return `${t}: รับ ${b.lastSeenAt?.slice(0, 16)} @ จุดพัก`;
  });
}

async function main() {
  console.log('Demo cycle mock — คลังกล่อง + ภาพรวม');
  console.log(`  tags:     ${TAGS.join(', ')} (ไม่ใช้พาเลท)`);
  console.log(`  interval: ${INTERVAL}ms`);
  console.log(`  api:      ${API}`);
  console.log('  คลังกล่อง: chips CRT-01,TOTE-01,CRT-02');
  console.log('  ภาพรวม: พร้อมส่งออก↔อยู่กับลูกค้า และ ขาเข้า↔ขาออก สลับทุกรอบ');
  console.log('');

  const tok = await login();
  let cycle = 1;
  let phase = 'out';

  for (;;) {
    try {
      const state = await getState(tok);
      const stats = applyPhase(state, phase, cycle);
      await putState(tok, state);
      console.log(
        `${stamp()}  ${phase.toUpperCase()}  cycle=${cycle}  | ภาพรวม พร้อมส่งออก=${stats.kInNow} อยู่กับลูกค้า=${stats.kOutNow} | events เข้า=${stats.move.inCount} ออก=${stats.move.outCount}`,
      );
      summarizeBoxes(state, phase).forEach((line) => console.log('   ', line));
      phase = phase === 'out' ? 'in' : 'out';
      cycle += 1;
    } catch (e) {
      console.error(`${stamp()}  ERROR`, e.message);
    }
    await sleep(INTERVAL);
  }
}

main().catch((e) => {
  console.error(e);
  process.exit(1);
});
