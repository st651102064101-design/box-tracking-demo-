/**
 * Gate operations as a first-class REST service — the same status transitions
 * the legacy UI performs client-side, but executed server-side so physical RFID
 * readers / integrations can POST scans directly.
 *
 * Box lifecycle (mirrors the original app):
 *   pending → (label) → out → warehouse → out → …   (cycles++ on each return)
 */
import { and, eq, inArray } from 'drizzle-orm';
import type { DB } from '../db/client.js';
import { boxes, boxTypes, locations, customers, config, gates, events, purchaseOrders, doRecords, employees, warehouses, gatePendingReads, activeSystem } from '../db/schema.js';
import { gateTypeOf } from '../lib/gateType.js';
import { withStockLock } from '../lib/stockLock.js';
import { boxSize, fitsSlot, tooBigMessage } from '../lib/boxFit.js';
import { findSlot } from './boxFit.js';
import { httpError } from '../middleware/error.js';
import { resolveBoxesByCodes } from './rfid.js';
import { epcTagCandidates } from '../lib/epcCodec.js';
import { boxGeometryValues } from './warehouseGeometry.js';
import { writeAuditLog } from './audit.js';

const DAY = 86_400_000;
const iso = () => new Date().toISOString();
const pad = (n: number, w: number) => String(n).padStart(w, '0');
/** Same shape as the legacy web UI's genDocNo('DO') (DO-YYYY-MM-DD-HHMMSS) —
 *  the fallback when a caller (PDA, an integration) ships a batch without its
 *  own DO number. It used to be `DO-${Date.now()}`, a raw epoch-ms stamp that
 *  looked nothing like the readable numbers the web app generates for the
 *  same kind of record. */
function genDoNo(): string {
  const d = new Date();
  return (
    `DO-${d.getFullYear()}-${pad(d.getMonth() + 1, 2)}-${pad(d.getDate(), 2)}-` +
    `${pad(d.getHours(), 2)}${pad(d.getMinutes(), 2)}${pad(d.getSeconds(), 2)}`
  );
}

async function warehouseOfGate(db: DB, gate: number): Promise<string> {
  const [row] = await db.select().from(gates).where(eq(gates.gateNo, gate));
  return row?.warehouseId ?? '';
}

/**
 * A scan has to land at a gate that actually exists. Without this, a mistyped
 * or stale gate number (a handheld still configured for a removed gate, an
 * integration with a typo) was accepted with an empty warehouse: the box
 * became 'warehouse' with no warehouse at all, and because an unknown
 * warehouse "fails open" in currentWhOf, it could then be shipped from any
 * gate. Reject it up front, before anything is touched.
 */
async function requireWarehouseOfGate(db: DB, gate: number): Promise<string> {
  const wh = await warehouseOfGate(db, gate);
  if (!wh) throw httpError(404, `ไม่พบประตูหมายเลข ${gate} ในระบบ — ตรวจสอบเลขประตูหรือเพิ่มประตูในข้อมูลหลักก่อน`, 'gate_not_found');
  return wh;
}

/**
 * Best-effort "which warehouse does this box currently belong to" — the typed
 * `location.wh` when it has one (shelved), otherwise the `wh` off the box's
 * most recent inbound history entry. A box received into pending-putaway
 * reaches `status: 'warehouse'` without a location stamped, so `location.wh`
 * alone under-reports which boxes are this warehouse's. Empty string means
 * genuinely unknown — callers must treat that as "don't know, don't block".
 */
function currentWhOf(row: typeof boxes.$inferSelect): string {
  const locWh = (row.location as Record<string, unknown> | null)?.wh;
  if (typeof locWh === 'string' && locWh) return locWh;
  const history = Array.isArray(row.history) ? (row.history as Record<string, unknown>[]) : [];
  for (let i = history.length - 1; i >= 0; i--) {
    const h = history[i];
    if ((h.dir === 'in' || h.dir === 'in-new') && typeof h.wh === 'string' && h.wh) return h.wh;
  }
  return '';
}

async function requireGateAllows(db: DB, gate: number, wh: string, way: 'in' | 'out'): Promise<void> {
  const [row] = await db.select().from(warehouses).where(eq(warehouses.id, wh));
  const type = gateTypeOf(row, gate);
  if (type !== 'both' && type !== way) {
    throw httpError(409, `ประตู ${gate} เป็นประตู${type === 'in' ? 'ขาเข้า' : 'ขาออก'} ใช้${way === 'in' ? 'รับเข้า' : 'จ่ายออก'}ไม่ได้`, 'gate_wrong_direction');
  }
}

/** A box that has now moved is no longer waiting in the reader's queue. */
async function clearPending(db: DB, gate: number, tags: string[]): Promise<void> {
  if (!tags.length) return;
  await db.delete(gatePendingReads).where(and(eq(gatePendingReads.gateNo, gate), inArray(gatePendingReads.tag, tags)));
}

/** Who performed a scan, as recorded on every box's history and event row. */
interface Operator {
  employeeId: string;
  recorder: string;
}

/**
 * Resolves the operator against the employee master.
 *
 * Handheld clients identify people by badge and send the employee id, so the
 * name written into history is looked up here rather than trusted from the
 * request — and an employee who is on leave or off the payroll is refused,
 * which makes the WMS "สถานะ" field an actual off-switch for the gate.
 *
 * `employeeId` stays optional so server-side integrations and the legacy web
 * UI, which only ever had a free-text recorder, keep working unchanged.
 */
export async function resolveOperator(
  db: DB,
  employeeId: string | undefined,
  recorder: string | undefined,
): Promise<Operator> {
  if (!employeeId) return { employeeId: '', recorder: recorder ?? 'api' };

  const [row] = await db.select().from(employees).where(eq(employees.id, employeeId));
  if (!row) throw httpError(404, `ไม่พบพนักงานรหัส ${employeeId}`, 'employee_not_found');

  const data = (row.data ?? {}) as Record<string, unknown>;
  const status = typeof data.status === 'string' ? data.status : 'active';
  if (status !== 'active') {
    throw httpError(
      403,
      `${row.name ?? employeeId} ไม่อยู่ในสถานะปฏิบัติงาน — ติดต่อหัวหน้างาน`,
      'employee_inactive',
    );
  }
  return { employeeId: row.id, recorder: row.name ?? recorder ?? employeeId };
}

export interface GateOutInput {
  /** Barcodes and/or RFID reads (EPC/TID) — resolved against boxes before
   *  anything else, so a handheld never has to know which kind of scan it
   *  captured. See services/rfid.ts. */
  tags: string[];
  customer: string;
  gate: number;
  doNo?: string;
  po?: string;
  employeeId?: string;
  recorder?: string;
  plate?: string;
  driver?: string;
  vehicleType?: string;
  /** Service account of the terminal that sent this, taken from the JWT. */
  device?: string;
  /** Which client sent this — 'web' (PC) or 'pda' (handheld). */
  platform?: string;
}

export function gateOut(db: DB, input: GateOutInput) {
  return withStockLock(() => shipOut(db, input));
}

async function shipOut(db: DB, input: GateOutInput) {
  const { tags, customer, gate } = input;
  await requireWarehouseOfGate(db, gate);
  const operator = await resolveOperator(db, input.employeeId, input.recorder);
  const { employeeId, recorder } = operator;
  const device = input.device ?? '';
  const platform = input.platform ?? '';
  const doNo = input.doNo ?? genDoNo();
  const po = input.po ?? '';
  const plate = input.plate ?? '';
  const driver = input.driver ?? '';
  const vehicleType = input.vehicleType ?? '';

  const [cust] = await db.select().from(customers).where(eq(customers.id, customer));
  if (!cust || cust.deletedAt) throw httpError(404, 'ไม่พบลูกค้า', 'customer_not_found');
  await requireGateAllows(db, gate, await requireWarehouseOfGate(db, gate), 'out');
  const [cfg] = await db.select().from(config);
  const { resolved, missing } = await resolveBoxesByCodes(db, tags);
  if (missing.length) throw httpError(404, `ไม่พบกล่อง: ${missing.join(', ')}`, 'box_not_found');
  // Barcode + RFID for the same box in one batch (mis-scan, or an operator
  // double-checking) must not ship it twice — dedupe on the canonical tag.
  const found = new Map(Array.from(resolved.values()).map((r) => [r.tag, r]));
  const canonicalTags = Array.from(new Set(Array.from(resolved.values()).map((r) => r.tag)));

  /* Only a box actually sitting in the warehouse can ship — mirrors scanOut()
   * in legacy.html exactly (out/lost/pending/hold/damage are all refused
   * there with a specific reason). This endpoint has no client-side gate in
   * front of it (a physical RFID reader or PDA calls it directly), so the
   * same business rule has to be enforced here too, or Hold/Damage/Lost stop
   * meaning anything the moment a scan comes from a device instead of the
   * web UI. */
  const NOT_SHIPPABLE: Record<string, string> = {
    out: 'ออกไปแล้ว (ยังไม่คืน)',
    lost: 'ถูกตีเป็นสูญหาย',
    pending: 'ยังไม่ติด Tag / ยังไม่เคยผ่าน Gate เข้าคลัง',
    hold: 'ถูกพักการใช้งาน (Hold) — ปลด Hold ก่อนจึงจ่ายออกได้',
    damage: 'สถานะชำรุด (Damage) — จ่ายออกไม่ได้',
  };
  const blocked = canonicalTags
    .map((tag) => ({ tag, status: found.get(tag)!.status }))
    .filter((b) => b.status !== 'warehouse');
  if (blocked.length) {
    const detail = blocked.map((b) => `${b.tag} (${NOT_SHIPPABLE[b.status] ?? b.status})`).join(', ');
    throw httpError(409, `จ่ายออกไม่ได้: ${detail}`, 'box_not_shippable');
  }

  const [existingDo] = await db.select().from(doRecords).where(eq(doRecords.id, doNo));
  const owner = (existingDo?.data as Record<string, unknown> | undefined)?.customer;
  if (owner && owner !== customer) {
    throw httpError(409, `เลขที่ DO ${doNo} เป็นของลูกค้ารายอื่น`, 'do_in_use');
  }
  const wh = await requireWarehouseOfGate(db, gate);
  // A box actually sitting in warehouse-A's inventory can't ship from
  // warehouse-B's gate — the same "this device belongs to one warehouse" rule
  // the PDA enforces client-side, repeated here since a physical reader or
  // other integration can call this endpoint with no PDA in front of it.
  // currentWhOf empty means genuinely unknown — fail open on that data gap
  // rather than block a legitimate shipment.
  const wrongWh = canonicalTags
    .map((tag) => ({ tag, row: found.get(tag)! }))
    .filter((b) => {
      const cwh = currentWhOf(b.row);
      return cwh !== '' && cwh !== wh;
    });
  if (wrongWh.length) {
    const detail = wrongWh.map((b) => `${b.tag} (${currentWhOf(b.row)})`).join(', ');
    throw httpError(409, `จ่ายออกไม่ได้ — ไม่ใช่กล่องของคลังนี้: ${detail}`, 'box_wrong_warehouse');
  }
  const returnDays = cust.returnDays ?? cfg?.agingDays ?? 15;
  const outTs = iso();
  const dueTs = new Date(Date.now() + returnDays * DAY).toISOString();
  const shipped: string[] = [];

  await db.transaction(async (tx) => {
    for (const tag of canonicalTags) {
      const row = found.get(tag)!;
      const b = { ...(row.data as Record<string, unknown>) };
      b.status = 'out';
      b.customer = customer;
      b.do = doNo;
      b.po = po;
      b.outGate = gate;
      b.outWh = wh;
      b.outAt = outTs;
      b.dueAt = dueTs;
      b.returnDays = returnDays;
      b.lastSeenAt = outTs;
      b.plate = plate;
      b.driver = driver;
      b.vehicleType = vehicleType;
      const history = Array.isArray(b.history) ? (b.history as unknown[]) : [];
      history.push({
        dir: 'out',
        ts: outTs,
        do: doNo,
        po,
        customer,
        gate,
        wh,
        recorder,
        employeeId,
        device,
        platform,
        dueAt: dueTs,
        returnDays,
        plate,
        driver,
        vehicleType,
      });
      b.history = history;

      await tx
        .update(boxes)
        .set({
          status: 'out',
          slotId: null,
          customer,
          doNo,
          po,
          outGate: gate,
          outWh: wh,
          outAt: new Date(outTs),
          dueAt: new Date(dueTs),
          lastSeenAt: new Date(outTs),
          history,
          data: b,
          updatedAt: new Date(),
        })
        .where(eq(boxes.tag, tag));

      await tx.insert(events).values({
        ts: new Date(outTs),
        platform: platform || null,
        data: {
          ts: outTs,
          dir: 'out',
          tag,
          type: row.type,
          do: doNo,
          po,
          customer,
          customerName: cust.name,
          gate,
          wh,
          recorder,
          employeeId,
          device,
          platform,
          plate,
          driver,
          vehicleType,
        },
      });
      shipped.push(tag);
    }

    await tx
      .insert(doRecords)
      .values({ id: doNo, data: { customer, po, returnDays } })
      .onConflictDoUpdate({ target: doRecords.id, set: { data: { customer, po, returnDays } } });
  });

  await clearPending(db, gate, shipped);

  return { ok: true, doNo, shipped, dueAt: dueTs, count: shipped.length };
}

export interface GateInInput {
  /** Barcodes and/or RFID reads (EPC/TID) — see GateOutInput.tags. */
  tags: string[];
  gate: number;
  employeeId?: string;
  recorder?: string;
  plate?: string;
  driver?: string;
  vehicleType?: string;
  /** Per-tag condition (see gateInSchema), keyed by whatever canonical tag
   *  resolveBoxesByCodes resolves the operator's scan to. */
  conditions?: Record<string, 'hold' | 'damage'>;
  /** Service account of the terminal that sent this, taken from the JWT. */
  device?: string;
  /** Which client sent this — 'web' (PC) or 'pda' (handheld). */
  platform?: string;
  /** 'return' refuses boxes that never left. */
  kind?: 'return';
  /** One shelf position for the whole batch — see gateInLocationSchema.
   *  Omitted means "leave wherever it already was" (pending-putaway). Never
   *  applied to a tag that landed on hold/damage instead of warehouse: a
   *  box set aside for inspection isn't the box a shelf was just picked
   *  for, and stamping the location on it anyway would just be wrong data
   *  the moment the flag gets cleared and it actually gets put away. */
  location?: { zone?: string; rack?: string; shelf?: string; slot?: string };
}

export function gateIn(db: DB, input: GateInInput) {
  return withStockLock(() => receiveIn(db, input));
}

async function receiveIn(db: DB, input: GateInInput) {
  const { tags, gate } = input;
  const wh = await requireWarehouseOfGate(db, gate);
  await requireGateAllows(db, gate, wh, 'in');
  const { employeeId, recorder } = await resolveOperator(db, input.employeeId, input.recorder);
  const device = input.device ?? '';
  const platform = input.platform ?? '';
  const plate = input.plate ?? '';
  const driver = input.driver ?? '';
  const vehicleType = input.vehicleType ?? '';
  const conditions = input.conditions ?? {};
  const inTs = iso();
  const { resolved, missing } = await resolveBoxesByCodes(db, tags);
  // Same-box dedupe as gateOut — see comment there.
  const canonicalTags = Array.from(new Set(Array.from(resolved.values()).map((r) => r.tag)));
  const found = new Map(Array.from(resolved.values()).map((r) => [r.tag, r]));
  const received: string[] = [];
  // Reported as the operator's own scanned code (barcode or RFID, whichever
  // they actually shot), not a canonical tag that was never resolved.
  const unknown: string[] = missing;

  /* A box that never left is already accounted for — scanning it in again (a
   * mis-scan, or a repeated receipt) must not silently re-stamp lastSeenAt and
   * log a second "received" event as if a shipment had just come off a truck.
   * Mirrors gateOut's NOT_SHIPPABLE guard: reject the whole batch up front,
   * before any row is touched. A held or damaged box is refused too: it never
   * left, and receiving it would quietly make it shippable again. Releasing it
   * is a deliberate step (POST /api/boxes/:tag/hold). */
  const IN_STOCK: Record<string, string> = {
    warehouse: 'อยู่ในคลังอยู่แล้ว',
    hold: 'ถูกพักการใช้งานอยู่ — ปลด Hold ก่อน',
    damage: 'สถานะชำรุด — ปลดสถานะก่อน',
  };
  const alreadyIn = canonicalTags.map((tag) => found.get(tag)!).filter((row) => row.status in IN_STOCK);
  if (alreadyIn.length) {
    const detail = alreadyIn.map((row) => `${row.tag} (${IN_STOCK[row.status]})`).join(', ');
    const flagged = alreadyIn.every((row) => row.status !== 'warehouse');
    throw httpError(409, `รับเข้าไม่ได้: ${detail}`, flagged ? 'box_flagged' : 'box_already_in_warehouse');
  }
  if (input.kind === 'return') {
    const fresh = canonicalTags.map((tag) => found.get(tag)!).filter((row) => !['out', 'lost'].includes(row.status));
    if (fresh.length) {
      throw httpError(409, `รับคืนไม่ได้: ${fresh.map((r) => r.tag).join(', ')} ยังไม่เคยจ่ายออก — ใช้เมนูรับเข้า`, 'not_a_return');
    }
  }
  /* Conditions may be keyed by the box tag or by whatever code was scanned. */
  const conditionOf = new Map<string, 'hold' | 'damage'>();
  for (const [code, row] of resolved) {
    const flag = conditions[row.tag] ?? conditions[code];
    if (flag) conditionOf.set(row.tag, flag);
  }

  /* A named shelf has to take every box that is going onto it. */
  const shelf = input.location ? await findSlot(db, wh, input.location) : undefined;
  if (shelf) {
    const big = canonicalTags.map((tag) => found.get(tag)!)
      .find((row) => !conditionOf.has(row.tag) && !fitsSlot(boxSize(row), shelf));
    if (big) throw httpError(409, tooBigMessage(big.tag, boxSize(big), shelf), 'box_too_big');
  }

  // A box is received wherever it physically shows up: shipping out from
  // warehouse-A and arriving at warehouse-B is a real inter-warehouse transfer,
  // not a mis-scan, so `wh` simply becomes the box's new warehouse regardless
  // of outWh. Gate Out keeps its own "only ship what is in this warehouse"
  // guard, which is what stops a genuine mis-scan from moving absent stock.

  await db.transaction(async (tx) => {
    for (const tag of canonicalTags) {
      const row = found.get(tag)!;
      const b = { ...(row.data as Record<string, unknown>) };
      const wasOut = b.status === 'out';
      // A box the operator flagged while scanning it in lands on 'hold' or
      // 'damage' instead of 'warehouse' — same statuses the box list already
      // filters by (see legacy.html's filtBoxStatus) — so it can't ship back
      // out (gateOut's NOT_SHIPPABLE map) until someone clears the flag.
      const condition = conditionOf.get(tag);
      const status = condition ?? 'warehouse';
      b.status = status;
      b.cycles = (Number(b.cycles) || 0) + (wasOut ? 1 : 0);
      b.lastSeenAt = inTs;
      // Only a box actually landing on 'warehouse' gets the chosen shelf —
      // see the docstring on GateInInput.location.
      const location =
        !condition && input.location
          ? { wh, zone: input.location.zone ?? '', rack: input.location.rack ?? '', shelf: input.location.shelf ?? '', slot: input.location.slot ?? '', gate: null, ts: inTs }
          : undefined;
      // A returned box flagged hold/damage must not keep (or gain) a real rack
      // position — it is not sellable/shippable stock, so it cannot sit on
      // screen looking like ordinary shelved inventory. Park it in quarantine;
      // a real position is only assigned again once the flag is cleared and the
      // box goes through the normal putaway endpoint.
      let locationDirty = false;
      if (condition === 'hold' || condition === 'damage') {
        b.location = { wh: '', zone: 'QUARANTINE_ZONE', rack: '', shelf: '', slot: '', gate: null, ts: inTs };
        locationDirty = true;
      }
      if (location) {
        b.location = location;
        locationDirty = true;
      }
      // Received at a different warehouse than the one it is still recorded in:
      // the old zone/rack/shelf/slot belongs to that other building, so it cannot
      // travel with the box. Re-home it on this warehouse with no position
      // (pending putaway) — otherwise the stale location.wh keeps winning in
      // currentWhOf and gateOut would refuse to ship it from where it stands.
      const curWh = (b.location as Record<string, unknown> | null)?.wh;
      if (!location && condition !== 'hold' && condition !== 'damage' && typeof curWh === 'string' && curWh && curWh !== wh) {
        b.location = { wh, zone: '', rack: '', shelf: '', slot: '', gate: null, ts: inTs };
        locationDirty = true;
      }
      b.plate = plate;
      b.driver = driver;
      b.vehicleType = vehicleType;
      // Who is returning it — captured before the trip fields are cleared.
      // A box coming back from 'lost' was last with a customer too.
      const cameBack = wasOut || row.status === 'lost';
      const returned = cameBack ? { customer: row.customer ?? '', do: row.doNo ?? '' } : { customer: '', do: '' };
      b.lostAt = null;
      b.lostReason = null;
      // Every inbound path in the legacy web UI clears these on return (see
      // legacy.html ~5552/5559/7296/4899) — a box back in the warehouse must
      // stop reporting the customer/DO/due-date from its last trip out, or
      // it keeps looking shipped even though status already says otherwise.
      b.customer = '';
      b.do = '';
      b.po = '';
      b.outGate = null;
      b.outWh = '';
      b.outAt = null;
      b.dueAt = null;
      const history = Array.isArray(b.history) ? (b.history as unknown[]) : [];
      history.push({
        dir: 'in',
        ts: inTs,
        ...returned,
        gate,
        wh,
        recorder,
        employeeId,
        device,
        platform,
        plate,
        driver,
        vehicleType,
        ...(condition ? { condition } : {}),
        ...(location ? { loc: location } : {}),
      });
      b.history = history;

      await tx
        .update(boxes)
        .set({
          status,
          cycles: (row.cycles ?? 0) + (wasOut ? 1 : 0),
          lastSeenAt: new Date(inTs),
          customer: null,
          doNo: null,
          po: null,
          outGate: null,
          outWh: null,
          outAt: null,
          dueAt: null,
          // Only touch the typed location column when this scan actually decided a
          // position — an explicit shelf, the quarantine park, or the re-home
          // above. An ordinary inbound with none of those still goes through the
          // dedicated putaway endpoint, same as always.
          ...(locationDirty ? { location: b.location } : {}),
          history,
          data: b,
          updatedAt: new Date(),
        })
        .where(eq(boxes.tag, tag));

      await tx.insert(events).values({
        ts: new Date(inTs),
        platform: platform || null,
        data: {
          ts: inTs,
          dir: wasOut ? 'in' : 'in-new',
          tag,
          type: row.type,
          do: returned.do,
          customer: returned.customer,
          gate,
          wh,
          recorder,
          employeeId,
          device,
          platform,
          plate,
          driver,
          vehicleType,
          ...(condition ? { condition } : {}),
          ...(location ? { loc: location } : {}),
        },
      });
      received.push(tag);
    }
  });


  await clearPending(db, gate, received);

  return { ok: true, received, unknown, count: received.length };
}

export interface GateReceiveInput {
  tags: string[];
  /** Unbound RFID tags: bound to a new (or still pending) box. */
  items?: { epc: string; code?: string }[];
  gate: number;
  boxType?: string;
  supplier?: string;
  employeeId?: string;
  recorder?: string;
  plate?: string;
  driver?: string;
  device?: string;
  platform?: string;
  /** Account that sent it, for the audit log. */
  actor: string;
  /** Purchase order this delivery is for, if any. Checked, never blocks. */
  poId?: string;
}

export interface PoCheck {
  id: string;
  lines: { boxType: string; qty: number; received: number; remaining: number }[];
  /** Received for a type with no line on this PO. */
  notOnPo: { boxType: string; count: number }[];
  /** Received beyond a line's quantity. */
  over: { boxType: string; count: number }[];
}

/** Boxes already received against a PO, by type, from the event log. */
async function receivedAgainst(db: DB, poId: string): Promise<Map<string, number>> {
  const rows = await db.select({ data: events.data }).from(events);
  const counts = new Map<string, number>();
  for (const r of rows) {
    const d = r.data as Record<string, unknown>;
    if (d.poId !== poId || d.dir !== 'in-new') continue;
    const type = String(d.type ?? '');
    counts.set(type, (counts.get(type) ?? 0) + 1);
  }
  return counts;
}

/** Compares this PO's lines with everything received against it so far. */
export async function checkPo(db: DB, poId: string, justReceived: Map<string, number>): Promise<PoCheck> {
  const [po] = await db.select().from(purchaseOrders).where(eq(purchaseOrders.id, poId));
  // Item lines are not compared with receiving yet; only box-type lines are.
  const lines = ((po.lines as { boxType?: string; qty: number }[]) ?? []).filter(
    (l): l is { boxType: string; qty: number } => Boolean(l.boxType),
  );
  // Called after this batch is written, so the event log already holds it.
  const counted = await receivedAgainst(db, poId);
  const lineTypes = new Set(lines.map((l) => l.boxType));
  const got = (type: string) => counted.get(type) ?? 0;
  return {
    id: poId,
    lines: lines.map((l) => {
      const received = got(l.boxType);
      return { boxType: l.boxType, qty: l.qty, received, remaining: Math.max(0, l.qty - received) };
    }),
    notOnPo: Array.from(justReceived.entries())
      .filter(([type]) => !lineTypes.has(type))
      .map(([boxType, count]) => ({ boxType, count })),
    over: lines
      .map((l) => ({ boxType: l.boxType, count: Math.max(0, got(l.boxType) - l.qty) }))
      .filter((o) => o.count > 0),
  };
}

/** What a barcode for a brand-new box may look like. */
const NEW_TAG = /^[A-Z0-9][A-Z0-9._-]{1,63}$/i;
/** A long run of hex is a raw EPC read, not a barcode someone printed. */
const RAW_EPC = /^[0-9A-F]{16,}$/i;

/**
 * Receive new goods: boxes that have never been in the warehouse. A barcode
 * the system does not know is registered with [boxType] and taken in at the
 * same time; a registered box still 'pending' is simply taken in. Either way it
 * lands in the warehouse with no shelf, i.e. awaiting putaway. Boxes that are
 * out, lost or already in stock are refused and nothing in the batch changes —
 * those belong to the Return screen or are already here.
 */
export function gateReceive(db: DB, input: GateReceiveInput) {
  return withStockLock(() => receiveNew(db, input));
}

async function receiveNew(db: DB, input: GateReceiveInput) {
  const { gate } = input;
  const wh = await requireWarehouseOfGate(db, gate);
  await requireGateAllows(db, gate, wh, 'in');
  const { employeeId, recorder } = await resolveOperator(db, input.employeeId, input.recorder);
  const codes = Array.from(new Set(input.tags.map((t) => t.trim()).filter(Boolean)));
  const { resolved, missing } = await resolveBoxesByCodes(db, codes);

  const all = await db.select({ tag: boxes.tag, status: boxes.status }).from(boxes);
  const byUpper = new Map(all.map((r) => [r.tag.toUpperCase(), r]));
  const shelfCodes = new Set((await db.select({ code: locations.code }).from(locations)).map((l) => l.code.toUpperCase()));

  const pending = new Set<string>();
  const notNew: string[] = [];
  /* Upper-cased key -> the code as scanned, so case never makes a second box. */
  const fresh = new Map<string, string>();
  const rejected: string[] = [];
  const take = (tag: string, status: string) => {
    if (status === 'pending') pending.add(tag);
    else notNew.push(tag);
  };
  for (const row of resolved.values()) take(row.tag, row.status);
  for (const code of missing) {
    /* A text EPC carries the barcode; a numeric one carries nothing to name a box by. */
    const decoded = epcTagCandidates(code)[0];
    const tag = decoded ?? code;
    const key = tag.toUpperCase();
    const known = byUpper.get(key);
    if (known) take(known.tag, known.status);
    else if (!NEW_TAG.test(tag) || (!decoded && RAW_EPC.test(tag)) || shelfCodes.has(key)) rejected.push(code);
    else if (!fresh.has(key)) fresh.set(key, tag);
  }
  /* Tags that name no box yet. Box key (upper-cased) -> EPC to bind. */
  const bind = new Map<string, string>();
  const items = Array.from(new Map((input.items ?? []).map((i) => [i.epc.toUpperCase(), i.code?.trim()])));
  if (items.length) {
    const taken = await resolveBoxesByCodes(db, items.map(([epc]) => epc));
    for (const row of taken.resolved.values()) notNew.push(row.tag);
  }
  const claim = (key: string, epc: string) => {
    if (bind.has(key)) throw httpError(409, `ชื่อ ${key} ถูกใช้กับแท็กมากกว่าหนึ่งใบ`, 'duplicate_name');
    bind.set(key, epc);
  };
  for (const [epc, code] of items) {
    if (!code) continue;
    const key = code.toUpperCase();
    const known = byUpper.get(key);
    if (known) {
      if (known.status !== 'pending') notNew.push(known.tag);
      else {
        pending.add(known.tag);
        claim(key, epc);
      }
    } else if (!NEW_TAG.test(code) || shelfCodes.has(key)) rejected.push(code);
    else {
      fresh.set(key, code);
      claim(key, epc);
    }
  }
  /* Auto names continue the highest numbered box, in its own spelling. */
  let prefix = 'box-';
  let width = 3;
  let last = 0;
  for (const name of [...all.map((r) => r.tag), ...fresh.values()]) {
    const m = /^(box-)(\d+)$/i.exec(name);
    if (m && Number(m[2]) > last) [prefix, width, last] = [m[1], m[2].length, Number(m[2])];
  }
  for (const [epc, code] of items) {
    if (code) continue;
    let name = '';
    do name = `${prefix}${String(++last).padStart(width, '0')}`;
    while (byUpper.has(name.toUpperCase()) || fresh.has(name.toUpperCase()));
    fresh.set(name.toUpperCase(), name);
    claim(name.toUpperCase(), epc);
  }
  if (notNew.length) {
    throw httpError(409, `รับเข้าไม่ได้: ${[...new Set(notNew)].join(', ')} ไม่ใช่ของใหม่ — ถ้าลูกค้าส่งคืนให้ใช้เมนูรับคืน`, 'not_new_box');
  }

  let type: typeof boxTypes.$inferSelect | undefined;
  if (fresh.size) {
    if (!input.boxType) throw httpError(400, 'มีบาร์โค้ดใหม่ ต้องเลือกประเภทกล่องก่อน', 'box_type_required');
    [type] = await db.select().from(boxTypes).where(eq(boxTypes.id, input.boxType));
    if (!type || type.deletedAt) throw httpError(400, 'ไม่พบประเภทกล่องนี้ในระบบ', 'unknown_box_type');
  }

  const ts = iso();
  const now = new Date(ts);
  const supplier = input.supplier ?? '';
  const trip = {
    gate, wh, recorder, employeeId,
    device: input.device ?? '', platform: input.platform ?? '',
    plate: input.plate ?? '', driver: input.driver ?? '',
    ...(supplier ? { supplier } : {}),
  };
  const location = { wh, zone: '', rack: '', shelf: '', slot: '', gate: null, ts };
  const poId = input.poId?.trim() || undefined;
  if (!poId) {
    // Inventory receives only against a purchase order; other systems may not have one.
    const [sys] = await db.select().from(activeSystem).where(eq(activeSystem.id, 1));
    if (sys?.systemId === 'inventory') {
      throw httpError(400, 'ระบบ Inventory ต้องมีใบสั่งซื้อก่อนรับเข้า', 'po_required');
    }
  }
  if (poId) {
    const [po] = await db.select().from(purchaseOrders).where(eq(purchaseOrders.id, poId));
    if (!po) throw httpError(404, `ไม่พบใบสั่งซื้อ ${poId}`, 'po_not_found');
    if (po.status !== 'open') throw httpError(409, `ใบสั่งซื้อ ${poId} ปิดแล้ว`, 'po_not_open');
  }
  const entry = { dir: 'in-new', ts, ...trip, ...(poId ? { poId } : {}) };
  const typeOf = new Map<string, string>();
  const received: string[] = [];

  await db.transaction(async (tx) => {
    const log = async (tag: string, boxTypeId: string | null) => {
      if (boxTypeId) typeOf.set(tag, boxTypeId);
      await tx.insert(events).values({
        ts: now,
        platform: input.platform || null,
        data: { ...entry, tag, type: boxTypeId, do: '', customer: '' },
      });
      received.push(tag);
    };

    for (const tag of fresh.values()) {
      const value = type!.value == null ? null : Number(type!.value);
      const geometry = boxGeometryValues({}, { ...(type!.data as Record<string, unknown>), dim: type!.dim, name: type!.name }, null);
      const history = [{ dir: 'reg', ts, recorder }, entry];
      const size = {
        widthCm: geometry.widthCm, heightCm: geometry.heightCm,
        depthCm: geometry.depthCm, materialType: geometry.materialType,
      };
      const rfidEpc = bind.get(tag.toUpperCase());
      await tx.insert(boxes).values({
        ...(rfidEpc ? { rfidEpc } : {}),
        tag, type: type!.id, value: value == null ? null : String(value), status: 'warehouse', cycles: 0,
        labeled: true, slotId: null, ...size, location, history, lastSeenAt: now, updatedAt: now,
        data: {
          tag, type: type!.id, value, status: 'warehouse', cycles: 0, customer: '', do: '', po: '',
          outGate: null, outWh: '', outAt: null, dueAt: null, location, lastSeenAt: ts, labeled: true,
          slotId: null, ...size, history, ...(supplier ? { supplier } : {}),
          ...(rfidEpc ? { rfidEpc } : {}),
        },
      });
      await log(tag, type!.id);
    }

    for (const tag of pending) {
      const [row] = await tx.select().from(boxes).where(eq(boxes.tag, tag));
      const history = [...(Array.isArray(row.history) ? (row.history as unknown[]) : []), entry];
      const rfidEpc = bind.get(tag.toUpperCase());
      const data = {
        ...(row.data as Record<string, unknown>),
        status: 'warehouse', labeled: true, location, lastSeenAt: ts, history,
        ...(supplier ? { supplier } : {}),
        ...(rfidEpc ? { rfidEpc } : {}),
      };
      await tx.update(boxes)
        .set({ status: 'warehouse', labeled: true, location, history, lastSeenAt: now, data, updatedAt: now, ...(rfidEpc ? { rfidEpc } : {}) })
        .where(eq(boxes.tag, tag));
      await log(tag, row.type);
    }
  });

  for (const tag of fresh.values()) {
    await writeAuditLog(db, {
      action: 'CREATE', actor: input.actor, itemId: tag, itemName: type!.name ?? tag,
      before: null, after: { tag, type: type!.id, status: 'warehouse', ...(supplier ? { supplier } : {}) },
    });
  }
  await clearPending(db, gate, received);
  const bound = received
    .filter((tag) => bind.has(tag.toUpperCase()))
    .map((tag) => ({ tag, epc: bind.get(tag.toUpperCase())! }));
  let po: PoCheck | undefined;
  if (poId) {
    const now = new Map<string, number>();
    for (const tag of received) {
      const t = typeOf.get(tag);
      if (t) now.set(t, (now.get(t) ?? 0) + 1);
    }
    po = await checkPo(db, poId, now);
  }
  return { ok: true, received, created: [...fresh.values()], bound, rejected, count: received.length, ...(po ? { po } : {}) };
}
