#!/usr/bin/env node
/**
 * Mock cycle for self-recording on คลังกล่อง
 *
 * Every 5s flips the same 3 boxes:
 *   OUT  → status ออกไปแล้ว / ส่งลูกค้า, location = ลูกค้า (บจก. เอเชีย ฟู้ดส์)
 *   IN   → status พร้อมส่งออก (พร้อมใช้งาน), location = จุดพัก (STG)
 *
 * How to record yourself:
 *   1. Start API + web, then: node scripts/demo-cycle-3boxes.mjs
 *   2. Login → คลังกล่อง → filter「ทั้งหมด」
 *   3. Search chips: CRT-01, TOTE-01, PLT-01
 *   4. Watch status + location flip every 5 seconds
 *
 * Env:
 *   API_URL   default http://127.0.0.1:4000
 *   INTERVAL  default 5000 (ms)
 *   USER/PASS default admin / admin123
 */
import { setTimeout as sleep } from 'timers/promises';

const API = process.env.API_URL || 'http://127.0.0.1:4000';
const INTERVAL = Number(process.env.INTERVAL || 5000);
const USER = process.env.DEMO_USER || 'admin';
const PASS = process.env.DEMO_PASS || 'admin123';

/** Fixed demo set — keep these three on screen while recording */
const TAGS = ['CRT-01', 'TOTE-01', 'PLT-01'];
const CUSTOMER = 'CUST-01';
const GATE_OUT = 1;
const GATE_IN = 6;

/** จุดพัก after inbound — shows as เขต จุดพัก · แร็ค STG-01 under warehouse */
const STAGING_LOC = {
  zone: 'จุดพัก',
  rack: 'STG-01',
  shelf: '',
  slot: '',
};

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

async function gate(tok, path, body) {
  const res = await fetch(`${API}/api/gate/${path}`, {
    method: 'POST',
    headers: {
      'Content-Type': 'application/json',
      Authorization: `Bearer ${tok}`,
    },
    body: JSON.stringify(body),
  });
  const text = await res.text();
  let j;
  try { j = JSON.parse(text); } catch { j = { raw: text }; }
  if (!res.ok) throw new Error(`gate/${path} ${res.status} ${text.slice(0, 200)}`);
  return j;
}

async function ensureStartOut(tok) {
  // Make sure we begin in OUT so the first visible beat is「ส่งออก」then flip to จุดพัก
  try {
    await gate(tok, 'out', {
      tags: TAGS,
      customer: CUSTOMER,
      gate: GATE_OUT,
      recorder: 'demo-cycle',
      doNo: `DO-CYCLE-START-${Date.now()}`,
    });
    console.log('[init] forced OUT (ส่งลูกค้า)');
  } catch (e) {
    // Already out is fine — gate refuses non-warehouse; try IN then OUT
    console.log('[init] out skipped:', e.message);
    try {
      await gate(tok, 'in', {
        tags: TAGS,
        gate: GATE_IN,
        recorder: 'demo-cycle',
        location: STAGING_LOC,
      });
      await gate(tok, 'out', {
        tags: TAGS,
        customer: CUSTOMER,
        gate: GATE_OUT,
        recorder: 'demo-cycle',
        doNo: `DO-CYCLE-START-${Date.now()}`,
      });
      console.log('[init] IN→OUT reset done');
    } catch (e2) {
      console.warn('[init] could not reset:', e2.message);
    }
  }
}

function stamp() {
  return new Date().toLocaleTimeString('th-TH', { hour12: false });
}

async function main() {
  console.log('Demo cycle mock');
  console.log(`  tags:     ${TAGS.join(', ')}`);
  console.log(`  interval: ${INTERVAL}ms`);
  console.log(`  api:      ${API}`);
  console.log('  UI tip: คลังกล่อง → ทั้งหมด → chips CRT-01,TOTE-01,PLT-01');
  console.log('');

  const tok = await login();
  await ensureStartOut(tok);
  await sleep(INTERVAL);

  let phase = 'in'; // next action: receive into จุดพัก
  for (;;) {
    try {
      if (phase === 'in') {
        const r = await gate(tok, 'in', {
          tags: TAGS,
          gate: GATE_IN,
          recorder: 'demo-cycle',
          location: STAGING_LOC,
        });
        console.log(`${stamp()}  IN  → พร้อมส่งออก @ จุดพัก   count=${r.count ?? TAGS.length}`);
        phase = 'out';
      } else {
        const r = await gate(tok, 'out', {
          tags: TAGS,
          customer: CUSTOMER,
          gate: GATE_OUT,
          recorder: 'demo-cycle',
          doNo: `DO-CYCLE-${Date.now()}`,
        });
        console.log(`${stamp()}  OUT → ส่งลูกค้า (เอเชีย ฟู้ดส์)  count=${r.count ?? TAGS.length}`);
        phase = 'in';
      }
    } catch (e) {
      console.error(`${stamp()}  ERROR`, e.message);
      // Attempt self-heal: try opposite direction next tick
      phase = phase === 'in' ? 'out' : 'in';
    }
    await sleep(INTERVAL);
  }
}

main().catch((e) => {
  console.error(e);
  process.exit(1);
});
