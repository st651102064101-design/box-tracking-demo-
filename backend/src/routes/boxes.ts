import { Router } from 'express';
import { and, count, desc, eq, inArray, ne, sql, type SQL } from 'drizzle-orm';
import { z } from 'zod';
import { getDb } from '../db/client.js';
import { boxes, boxTypes, locations, racks, slots, warehouses } from '../db/schema.js';
import { asyncHandler, httpError } from '../middleware/error.js';
import { requireAuth, requirePermission } from '../middleware/auth.js';
import { rfidAssociateSchema } from '../validators/schemas.js';
import { associateTag, detachTag, resolveBoxByCode } from '../services/rfid.js';
import { withStockLock } from '../lib/stockLock.js';
import { boxSize, fitsSlot, tooBigMessage } from '../lib/boxFit.js';
import { writeAuditLog } from '../services/audit.js';
import { boxGeometryValues } from '../services/warehouseGeometry.js';
import { bump } from '../lib/bus.js';
import { resolveOperator } from '../services/gate.js';

/** Read-only box queries (real reporting API alongside the state bridge). */
export const boxesRouter = Router();
boxesRouter.use(requireAuth);
/* RBAC replaces the old blanket admin/staff check: each write now names the
   permission it actually needs, so a role can be allowed to register boxes
   without also being allowed to delete them. */
const canCreate = requirePermission('box.create');
const canUpdate = requirePermission('box.update');

/** Every normalized rack slot represents two pallet positions in the 3D
 * warehouse. Keep the operational endpoints on the same rule as the scene. */
const SLOT_CAPACITY = 2;
const OCCUPYING_STATUSES = ['warehouse', 'hold', 'damage'] as const;

const text = (value: unknown) => String(value ?? '').trim();
const recordOf = (value: unknown): Record<string, unknown> =>
  value && typeof value === 'object' && !Array.isArray(value) ? value as Record<string, unknown> : {};
const isReportedFull = (value: unknown) => text(recordOf(value).reportedFullAt) !== '';

type NormalizedSlot = {
  widthCm: number;
  heightCm: number;
  depthCm: number;
  id: string;
  shelfCode: string;
  slotCode: string;
  data: unknown;
  warehouseId: string;
  zone: string;
  rackCode: string;
};

/**
 * Count-by-status only — backs the filter-tab badges (see legacy.html's
 * `#invStatusSeg`) without pulling every box's full jsonb `data` blob the way
 * GET / does. Kept as its own route (not a query flag on GET /) so the
 * dashboard can poll/refresh badge counts on their own cadence, independent
 * of whatever's driving the main table's load. Relies on boxes_status_idx
 * (see schema.sql) so this stays a fast index-only scan as the table grows.
 *
 * The 'pending' bucket is split the same way legacy.html's own
 * localStatusCounts()/statusPill() split it: status='pending' with
 * labeled=true is really "รอ Putaway" (barcode done, just hasn't been
 * gated in yet), not "รอติดบาร์โค้ด". Grouping by status alone and letting
 * the client's Object.assign(local, byStatus) overwrite the client's
 * already-correct split reintroduced that exact double-count bug — this
 * bucket expression has to match on both ends.
 */
const STATUS_BUCKET = sql<string>`case when ${boxes.status} = 'pending' and ${boxes.labeled} = true then 'pendingPutaway' else ${boxes.status} end`;
boxesRouter.get(
  '/status-summary',
  asyncHandler(async (_req, res) => {
    const db = getDb();
    const rows = await db
      .select({ bucket: STATUS_BUCKET, count: count() })
      .from(boxes)
      .groupBy(STATUS_BUCKET);
    const byStatus: Record<string, number> = {};
    for (const r of rows) byStatus[r.bucket] = Number(r.count);
    res.json({ byStatus });
  }),
);

/**
 * The PDA's "รับเข้า" (Gate In) three-way shelf choice — "ตามที่ระบบแนะนำ" is
 * this endpoint: the first location on [wh]'s own master list (an admin's
 * defined rack/shelf/slot layout, see the `locations` table) that still has
 * room. A physical slot has two pallet positions, matching the 3D scene and
 * putaway validation below. Held/damaged boxes still occupy physical space,
 * and an operator's explicit "slot full" report always wins. Returns `{ suggestion:
 * null }` (200, not 404) when the warehouse has no master locations defined
 * yet, or every one of them already has a box — both are "nothing to
 * suggest", not an error, and the PDA falls back to its other two choices
 * (pick by hand, or leave pending-putaway) either way.
 */
boxesRouter.get(
  '/suggest-location',
  asyncHandler(async (req, res) => {
    const wh = typeof req.query.wh === 'string' ? req.query.wh.trim() : '';
    if (!wh) throw httpError(400, 'ต้องระบุคลัง', 'wh_required');
    const db = getDb();
    const locRows = await db.select().from(locations).where(eq(locations.wh, wh));
    // `reason` distinguishes "nobody ever defined a shelf layout for this
    // warehouse" from "every defined shelf already has a box on it" — both
    // render as the same "nothing to suggest" outcome to the client, but a
    // dev/ops person staring at this response while debugging "the PDA says
    // no shelf found and I can see empty ones" needs to tell them apart, since
    // the fixes are completely different (define locations vs. free up a
    // shelf / the request wasn't reaching this code at all).
    if (!locRows.length) return res.json({ suggestion: null, reason: 'no_master_locations' });

    const boxRows = await db
      .select({ location: boxes.location })
      .from(boxes)
      .where(inArray(boxes.status, [...OCCUPYING_STATUSES]));
    const key = (l: { wh?: unknown; zone?: unknown; rack?: unknown; shelf?: unknown; slot?: unknown }) =>
      `${l.wh ?? ''}|${l.zone ?? ''}|${l.rack ?? ''}|${l.shelf ?? ''}|${l.slot ?? ''}`;
    const occupied = new Map<string, number>();
    boxRows.forEach((row) => {
      const locationKey = key((row.location ?? {}) as Record<string, unknown>);
      occupied.set(locationKey, (occupied.get(locationKey) ?? 0) + 1);
    });

    /* With ?tag= the suggestion also has to be a slot that box fits. */
    const tag = typeof req.query.tag === 'string' ? req.query.tag.trim() : '';
    const [wanted] = tag ? await db.select().from(boxes).where(eq(boxes.tag, tag)) : [];
    const sizes = new Map((wanted ? await db.select().from(slots) : []).map((s) => [s.id, s]));
    const fits = (code: string) => {
      const slot = sizes.get(code);
      return !wanted || !slot || fitsSlot(boxSize(wanted), slot);
    };

    const free = locRows.find((loc) => !isReportedFull(loc.data) && fits(loc.code) && (occupied.get(key(loc)) ?? 0) < SLOT_CAPACITY);
    if (!free) return res.json({ suggestion: null, reason: 'all_occupied' });
    res.json({
      suggestion: {
        zone: free.zone ?? '',
        rack: free.rack ?? '',
        shelf: free.shelf ?? '',
        slot: free.slot ?? '',
        occupancy: occupied.get(key(free)) ?? 0,
        capacity: SLOT_CAPACITY,
      },
    });
  }),
);

boxesRouter.get(
  '/',
  asyncHandler(async (req, res) => {
    const db = getDb();
    const conds: SQL[] = [];
    if (typeof req.query.status === 'string') conds.push(eq(boxes.status, req.query.status));
    if (typeof req.query.customer === 'string') conds.push(eq(boxes.customer, req.query.customer));
    const limit = Math.min(Number(req.query.limit ?? 200) || 200, 1000);

    const rows = await db
      .select()
      .from(boxes)
      .where(conds.length ? and(...conds) : undefined)
      .orderBy(desc(boxes.updatedAt))
      .limit(limit);

    res.json({ count: rows.length, items: rows.map((r) => r.data) });
  }),
);

const createBoxSchema = z.object({
  tag: z.string().trim().min(1, 'ต้องระบุรหัสกล่อง (บาร์โค้ด)'),
  type: z.string().trim().min(1, 'ต้องระบุประเภทกล่อง'),
  // Both optional and both free text — scanned off a supplier's own lot/expiry
  // barcode where one exists, typed where it doesn't. They round-trip through
  // `data` (composeState returns a box's `data` verbatim), so the print-label
  // templates that already read b.lot/b.expiry in legacy.html find something
  // to render instead of always getting undefined.
  lot: z.string().trim().optional(),
  expiry: z.string().trim().optional(),
});

/**
 * Registers a brand-new box straight off a supplier delivery — the PDA
 * counterpart to legacy.html's "ลงทะเบียนกล่อง" tab (single-box path; the
 * web's own bulk-prefix generator is a desktop-only workflow this doesn't
 * try to replicate). Starts the same lifecycle legacy.html's own
 * `$('#btnAddBox').onclick` does: status 'pending', labeled false, an empty
 * location, and a `history: [{dir:'reg', ...}]` entry — a box is only really
 * "in the warehouse" after label + putaway (see the two routes below).
 *
 * `data` is built to the exact shape legacy.html's own `S.boxes[tag]`
 * object has, not just the typed columns, because GET /api/state only ever
 * surfaces `data` to the frontend (see composeState in services/state.ts) —
 * a box created here with the typed columns right but `data` wrong would
 * look correct in this API's own responses and simply not exist on the web
 * dashboard.
 */
boxesRouter.post(
  '/',
  canCreate,
  asyncHandler((req, res) => withStockLock(async () => {
    const input = createBoxSchema.parse(req.body);
    const db = getDb();
    const tag = input.tag.toUpperCase();

    const existing = await db.select({ tag: boxes.tag }).from(boxes).where(eq(boxes.tag, tag));
    if (existing.length) throw httpError(409, `มีกล่องรหัส ${tag} อยู่แล้ว`, 'tag_taken');

    const [bt] = await db.select().from(boxTypes).where(eq(boxTypes.id, input.type));
    if (!bt || bt.deletedAt) throw httpError(400, 'ไม่พบประเภทกล่องนี้ในระบบ', 'unknown_box_type');
    const value = bt.value == null ? null : Number(bt.value);

    const now = new Date();
    const ts = now.toISOString();
    // `dim`/`name` are typed Box Type columns. Older rows usually mirror
    // them in `data`, but API-created/imported rows are not required to, so
    // pass the authoritative columns explicitly when sizing a new box.
    const geometry = boxGeometryValues({}, {
      ...(bt.data as Record<string, unknown>),
      dim: bt.dim,
      name: bt.name,
    }, null);
    const location = { wh: '', zone: '', rack: '', shelf: '', slot: '', gate: null, ts };
    const history = [{ dir: 'reg', ts, recorder: req.user!.username }];
    const data = {
      tag,
      type: input.type,
      value,
      status: 'pending',
      cycles: 0,
      customer: '',
      do: '',
      po: '',
      outGate: null,
      outWh: '',
      outAt: null,
      dueAt: null,
      location,
      lastSeenAt: ts,
      labeled: false,
      slotId: null,
      widthCm: geometry.widthCm,
      heightCm: geometry.heightCm,
      depthCm: geometry.depthCm,
      materialType: geometry.materialType,
      history,
      ...(input.lot ? { lot: input.lot } : {}),
      ...(input.expiry ? { expiry: input.expiry } : {}),
    };
    await db.insert(boxes).values({
      tag,
      type: input.type,
      value: value == null ? null : String(value),
      status: 'pending',
      cycles: 0,
      labeled: false,
      slotId: null,
      widthCm: geometry.widthCm,
      heightCm: geometry.heightCm,
      depthCm: geometry.depthCm,
      materialType: geometry.materialType,
      location,
      history,
      data,
      updatedAt: now,
    });
    await writeAuditLog(db, {
      action: 'CREATE',
      actor: req.user!.username,
      itemId: tag,
      itemName: bt.name ?? tag,
      before: null,
      after: data,
    });
    bump(req.get('X-Client-Id'), 'warehouse3d');
    res.json(data);
  })),
);

/**
 * Confirms the physical barcode sticker is actually on the box — a
 * distinct step from creating the row (which can happen before the label's
 * printed) and from Putaway (which can't happen before this: an unlabeled
 * box has no barcode a gate scan could ever resolve again). Mirrors
 * legacy.html's "ยืนยันติดป้ายเสร็จแล้ว" button.
 */
boxesRouter.post(
  '/:tag/label',
  canUpdate,
  asyncHandler((req, res) => withStockLock(async () => {
    const db = getDb();
    const [box] = await db.select().from(boxes).where(eq(boxes.tag, req.params.tag));
    if (!box) throw httpError(404, 'ไม่พบกล่อง', 'box_not_found');
    if (box.labeled) throw httpError(409, `กล่อง ${box.tag} ติดป้ายไปแล้ว`, 'already_labeled');

    const ts = new Date().toISOString();
    const prevHistory = Array.isArray(box.history) ? (box.history as unknown[]) : [];
    const history = [...prevHistory, { dir: 'label', ts, recorder: req.user!.username }];
    const data = {
      ...(box.data as Record<string, unknown>),
      labeled: true,
      labeledAt: ts,
      labeledBy: req.user!.username,
      history,
    };
    await db
      .update(boxes)
      .set({ labeled: true, history, data, updatedAt: new Date() })
      .where(eq(boxes.tag, req.params.tag));
    bump(req.get('X-Client-Id'), 'warehouse3d');
    res.json(data);
  })),
);

const putawaySchema = z.object({
  wh: z.string().trim().min(1, 'ต้องระบุคลัง'),
  zone: z.string().trim().optional().default(''),
  rack: z.string().trim().optional().default(''),
  shelf: z.string().trim().optional().default(''),
  slot: z.string().trim().optional().default(''),
  // A selective-rack bay has two physical pallet positions.  Persist this
  // visual location with the inventory record so a reload never moves a box
  // chosen on the right back to the default left position.
  side: z.enum(['left', 'right']).optional(),
  // Who is standing at the shelf; the name is looked up from the id.
  employeeId: z.string().optional(),
  recorder: z.string().optional(),
});

/**
 * Places a labeled box on an actual shelf position — the last step of
 * receiving from a supplier, and also how a box already in the warehouse
 * gets relocated. Mirrors legacy.html's putaway modal (`wasPendingPutaway`
 * in that file's own handler), including the same distinction it draws: a
 * box reaching a shelf for the first time logs `dir:'putaway'`, one that was
 * already on a shelf logs `dir:'relocate'`.
 */
boxesRouter.post(
  '/:tag/putaway',
  canUpdate,
  asyncHandler((req, res) => withStockLock(async () => {
    const input = putawaySchema.parse(req.body);
    const db = getDb();
    // Before the transaction: the lookup uses its own connection.
    const operator = input.employeeId
      ? await resolveOperator(db, input.employeeId, input.recorder)
      : { employeeId: '', recorder: req.user!.username };
    const data = await db.transaction(async (tx) => {
      const [box] = await tx.select().from(boxes).where(eq(boxes.tag, req.params.tag));
      if (!box) throw httpError(404, 'ไม่พบกล่อง', 'box_not_found');
      if (!box.labeled) throw httpError(409, `กล่อง ${box.tag} ต้องติดป้ายบาร์โค้ดก่อน Putaway`, 'not_labeled');
      if (!['pending', 'warehouse'].includes(box.status)) {
        throw httpError(
          409,
          `กล่อง ${box.tag} สถานะ "${box.status}" ไม่สามารถ Putaway หรือย้ายชั้นได้`,
          'box_not_putaway_eligible',
        );
      }

      const [warehouse] = await tx
        .select({ id: warehouses.id })
        .from(warehouses)
        .where(eq(warehouses.id, input.wh));
      if (!warehouse) throw httpError(404, 'ไม่พบคลัง', 'warehouse_not_found');

      let targetSlot: NormalizedSlot | null = null;
      const hasExactLocation = Boolean(input.zone && input.rack && input.shelf && input.slot);
      if (hasExactLocation) {
        [targetSlot] = await tx
          .select({
            id: slots.id,
            shelfCode: slots.shelfCode,
            slotCode: slots.slotCode,
            data: slots.data,
            warehouseId: racks.warehouseId,
            widthCm: slots.widthCm,
            heightCm: slots.heightCm,
            depthCm: slots.depthCm,
            zone: racks.zone,
            rackCode: racks.code,
          })
          .from(slots)
          .innerJoin(racks, eq(slots.rackId, racks.id))
          .where(and(
            eq(racks.warehouseId, input.wh),
            eq(racks.zone, input.zone),
            eq(racks.code, input.rack),
            eq(slots.shelfCode, input.shelf),
            eq(slots.slotCode, input.slot),
          ));

        if (!targetSlot) {
          // Older installations may use the endpoint without a Location
          // Master at all. Keep that legacy flow working, but once a warehouse
          // has normalized geometry an exact 3D destination must exist.
          const [geometry] = await tx
            .select({ id: racks.id })
            .from(racks)
            .where(eq(racks.warehouseId, input.wh))
            .limit(1);
          if (geometry) throw httpError(404, 'ไม่พบช่องจัดเก็บที่เลือก', 'slot_not_found');
        }
      }

      if (targetSlot) {
        if (!fitsSlot(boxSize(box), targetSlot)) {
          throw httpError(409, tooBigMessage(box.tag, boxSize(box), targetSlot), 'box_too_big');
        }
        // Serialise concurrent placements into this physical slot. Without a
        // row lock, two clients can both observe the last free pallet position
        // and overfill it before either transaction commits.
        await tx.execute(sql`select id from slots where id = ${targetSlot.id} for update`);
        // A forklift may pick up an already stored box and return that exact
        // box to the same bay. A manual “full” report blocks *new* stock but
        // must not turn this reversible operation into a dead end.
        const returningToCurrentSlot = box.slotId === targetSlot.id;
        if (isReportedFull(targetSlot.data) && !returningToCurrentSlot) {
          throw httpError(409, 'ช่องจัดเก็บนี้ถูกแจ้งว่าเต็ม', 'slot_full');
        }
        const [occupancy] = await tx
          .select({ count: count() })
          .from(boxes)
          .where(and(
            eq(boxes.slotId, targetSlot.id),
            inArray(boxes.status, [...OCCUPYING_STATUSES]),
            ne(boxes.tag, box.tag),
          ));
        if (Number(occupancy?.count ?? 0) >= SLOT_CAPACITY) {
          throw httpError(409, `ช่องจัดเก็บนี้เต็มแล้ว (${SLOT_CAPACITY}/${SLOT_CAPACITY})`, 'slot_full');
        }
      }

      /* Putaway is the first trip to a shelf: still pending, or received into
         the warehouse with no zone/rack yet. Anything shelved is a relocate. */
      const from = (box.location ?? {}) as Record<string, unknown>;
      const firstShelving = box.status === 'pending' || (!from.zone && !from.rack);
      const ts = new Date().toISOString();
      const location = {
        wh: input.wh,
        zone: input.zone,
        rack: input.rack,
        shelf: input.shelf,
        slot: input.slot,
        gate: null,
        ts,
      };
      const prevHistory = Array.isArray(box.history) ? (box.history as unknown[]) : [];
      const history = [
        ...prevHistory,
        {
          dir: firstShelving ? 'putaway' : 'relocate',
          ts,
          wh: input.wh,
          loc: location,
          recorder: operator.recorder,
          ...(operator.employeeId ? { employeeId: operator.employeeId } : {}),
        },
      ];
      const nextData = {
        ...(box.data as Record<string, unknown>),
        status: 'warehouse',
        location,
        slotId: targetSlot?.id ?? null,
        lastSeenAt: ts,
        history,
        ...(input.side ? { slotSide: input.side } : {}),
      };
      await tx
        .update(boxes)
        .set({
          status: 'warehouse',
          slotId: targetSlot?.id ?? null,
          location,
          history,
          lastSeenAt: new Date(ts),
          data: nextData,
          updatedAt: new Date(ts),
        })
        .where(eq(boxes.tag, req.params.tag));
      return nextData;
    });
    bump(req.get('X-Client-Id'), 'warehouse3d');
    res.json(data);
  })),
);

/**
 * Accepts whatever the scanner produced — a plain barcode ("BOX-015") or an
 * RFID read (EPC or TID hex) — and resolves it against all three the same
 * way gate.ts does, so a PDA never has to know which kind of code it just
 * scanned before looking a box up.
 */
boxesRouter.get(
  '/:code',
  asyncHandler(async (req, res) => {
    const row = await resolveBoxByCode(getDb(), req.params.code);
    if (!row) throw httpError(404, 'ไม่พบกล่อง', 'box_not_found');
    res.json(row.data);
  }),
);

/**
 * Associate (or, with `replace: true`, re-associate after a damaged tag
 * swap) an RFID tag to a box that's already registered by barcode. See
 * services/rfid.ts for the reused-TID and already-tagged exception rules.
 */
boxesRouter.post(
  '/:tag/rfid',
  canUpdate,
  asyncHandler(async (req, res) => {
    const input = rfidAssociateSchema.parse(req.body);
    const result = await associateTag(getDb(), {
      tag: req.params.tag,
      rfidTid: input.rfidTid?.toUpperCase() ?? null,
      rfidEpc: input.rfidEpc.toUpperCase(),
      replace: input.replace,
      actor: req.user!.username,
    });
    /* A PDA tag bind never goes through PUT /api/state, so the dashboard's
       SSE stream (see gate.ts for the same reasoning) has to be told here
       too — otherwise the web only picks it up on its next manual refresh. */
    bump(req.get('X-Client-Id'), 'warehouse3d');
    res.json(result);
  }),
);

/** Detaches whatever RFID tag a box currently carries. */
boxesRouter.delete(
  '/:tag/rfid',
  canUpdate,
  asyncHandler(async (req, res) => {
    const result = await detachTag(getDb(), req.params.tag, req.user!.username);
    bump(req.get('X-Client-Id'), 'warehouse3d');
    res.json(result);
  }),
);

const holdSchema = z.object({
  // 'warehouse' is release — the box goes back to being pickable. Kept as
  // one endpoint/one verb rather than a separate /release route, because
  // hold/damage/release are really one PDA screen (a status toggle with a
  // reason), not three different actions.
  status: z.enum(['hold', 'damage', 'warehouse']),
  reason: z.string().trim().max(500).optional().default(''),
});

/**
 * Sets or clears hold/damage on a box that's already in the warehouse —
 * the PDA counterpart to a box found damaged on a shelf, or one that needs
 * pulling from pick eligibility for QC, *after* it already cleared Gate In.
 * Gate In's own condition flags (see ApiClient.gateIn's `conditions`) cover
 * the same statuses at receiving time; this is the only way to reach them
 * any other time.
 *
 * Deliberately narrow about which boxes this applies to: 'out' (already
 * shipped) and 'pending'/'lost' boxes aren't sitting on a shelf for an
 * operator to have found a problem with, so holding them here wouldn't mean
 * anything a person standing in the warehouse could have observed. Only
 * 'warehouse'/'hold'/'damage' — i.e. a box physically on hand — can move
 * between those three.
 */
boxesRouter.post(
  '/:tag/hold',
  canUpdate,
  asyncHandler((req, res) => withStockLock(async () => {
    const input = holdSchema.parse(req.body);
    const db = getDb();
    const [box] = await db.select().from(boxes).where(eq(boxes.tag, req.params.tag));
    if (!box) throw httpError(404, 'ไม่พบกล่อง', 'box_not_found');
    if (!['warehouse', 'hold', 'damage'].includes(box.status)) {
      throw httpError(
        409,
        `กล่อง ${box.tag} สถานะ "${box.status}" ไม่สามารถพัก/แจ้งชำรุดได้ — ต้องอยู่ในคลังเท่านั้น`,
        'box_not_in_warehouse',
      );
    }
    if (box.status === input.status) {
      throw httpError(409, `กล่อง ${box.tag} อยู่ในสถานะนี้อยู่แล้ว`, 'status_unchanged');
    }

    const ts = new Date();
    const dir = input.status === 'warehouse' ? 'release' : input.status; // 'hold' | 'damage' | 'release'
    const prevHistory = Array.isArray(box.history) ? (box.history as unknown[]) : [];
    const history = [
      ...prevHistory,
      { dir, ts: ts.toISOString(), reason: input.reason, recorder: req.user!.username },
    ];
    const data = { ...(box.data as Record<string, unknown>), status: input.status, history };
    await db
      .update(boxes)
      .set({ status: input.status, history, data, updatedAt: ts })
      .where(eq(boxes.tag, req.params.tag));
    await writeAuditLog(db, {
      action: dir === 'release' ? 'ปลดพัก' : dir === 'hold' ? 'พักสินค้า' : 'แจ้งชำรุด',
      actor: req.user!.username,
      itemId: box.tag,
      itemName: box.tag,
      before: { status: box.status },
      after: { status: input.status, reason: input.reason },
    });
    bump(req.get('X-Client-Id'), 'warehouse3d');
    res.json(data);
  })),
);

export default boxesRouter;
