import { Router, type NextFunction, type Request, type Response } from 'express';
import { z } from 'zod';
import { and, asc, eq, inArray, sql } from 'drizzle-orm';
import { getDb } from '../db/client.js';
import { activeSystem, boxItems, boxes, events, itemBarcodes, itemFields, items, purchaseOrders, sequences } from '../db/schema.js';
import { writeAuditLog } from '../services/audit.js';
import { requireAuth, requirePermission } from '../middleware/auth.js';
import { asyncHandler, httpError } from '../middleware/error.js';

/**
 * Items (รายการสินค้า) that boxes hold. Only the Inventory system uses them:
 * every route here refuses with 409 unless Inventory is the active system, so
 * the other systems keep working exactly as before and never see these rows.
 */
export const itemsRouter = Router();
itemsRouter.use(requireAuth);

/** Refuses unless the server's active system is Inventory. */
async function requireInventory(_req: Request, _res: Response, next: NextFunction) {
  try {
    const [row] = await getDb().select().from(activeSystem).where(eq(activeSystem.id, 1));
    if ((row?.systemId ?? 'full') !== 'inventory') {
      throw httpError(409, 'ระบบนี้ไม่ได้ใช้รายการสินค้า', 'not_inventory_system');
    }
    next();
  } catch (e) {
    next(e);
  }
}
itemsRouter.use(requireInventory);

const KEY = /^[a-z][a-z0-9_]{1,40}$/;
const fieldKind = z.enum(['text', 'number', 'date']);

const extraValue = z.union([z.string().max(500), z.number(), z.boolean(), z.null()]);
const itemBody = z.object({
  id: z.string().trim().min(1).max(40).optional(),
  name: z.string().trim().min(1, 'กรอกชื่อรายการ').max(160),
  category: z.string().trim().max(80).default(''),
  unit: z.string().trim().max(20).default(''),
  code: z.string().trim().max(60).nullable().optional(),
  extra: z.record(z.string().regex(KEY), extraValue).default({}),
  active: z.boolean().default(true),
  status: z.enum(['draft', 'active']).default('active'),
});
const fieldsBody = z.object({
  fields: z
    .array(z.object({ key: z.string().regex(KEY, 'คีย์ต้องเป็นอักษรอังกฤษเล็ก ตัวเลข หรือ _'), label: z.string().trim().min(1).max(80), kind: fieldKind.default('text') }))
    .max(40),
});

/** Every key in `extra` must be a custom field the customer has defined. */
async function checkExtraKeys(extra: Record<string, unknown>) {
  const defined = new Set((await getDb().select().from(itemFields)).map((f) => f.key));
  const unknown = Object.keys(extra).filter((k) => !defined.has(k));
  if (unknown.length) throw httpError(400, `ไม่มีฟิลด์ ${unknown.join(', ')} ในระบบ`, 'unknown_item_field');
}

/** ITM-0001, ITM-0002, … counted from the highest number in the table. */
async function nextItemId(): Promise<string> {
  const rows = await getDb().select({ id: items.id }).from(items);
  const top = rows.reduce((n, r) => {
    const m = /^ITM-(\d+)$/.exec(r.id);
    return m ? Math.max(n, Number(m[1])) : n;
  }, 0);
  return `ITM-${String(top + 1).padStart(4, '0')}`;
}

itemsRouter.get(
  '/',
  asyncHandler(async (_req, res) => {
    const rows = await getDb().select().from(items).orderBy(asc(items.name));
    res.json({ items: rows });
  }),
);

itemsRouter.get(
  '/fields',
  asyncHandler(async (_req, res) => {
    const rows = await getDb().select().from(itemFields).orderBy(asc(itemFields.sortOrder));
    res.json({ fields: rows });
  }),
);

itemsRouter.get(
  '/barcodes',
  requirePermission('box.view'),
  asyncHandler(async (_req, res) => {
    const rows = await getDb().select({barcode:itemBarcodes.barcode,itemId:itemBarcodes.itemId,unitsPerPack:itemBarcodes.unitsPerPack,name:items.name,code:items.code})
      .from(itemBarcodes).innerJoin(items,eq(items.id,itemBarcodes.itemId)).orderBy(asc(items.name));
    res.json({barcodes:rows});
  }),
);

const itemBarcodeBody = z.object({barcode:z.string().trim().min(1).max(128),itemId:z.string().trim().min(1).max(40),unitsPerPack:z.number().int().positive().max(100000)});
itemsRouter.post(
  '/barcodes',
  requirePermission('master.manage'),
  asyncHandler(async (req,res) => {
    const input=itemBarcodeBody.parse(req.body),db=getDb();
    const [item]=await db.select({id:items.id}).from(items).where(eq(items.id,input.itemId));
    if(!item)throw httpError(404,'ไม่พบรายการสินค้านี้','item_not_found');
    const [existing]=await db.select().from(itemBarcodes).where(eq(itemBarcodes.barcode,input.barcode));
    if(existing&&existing.itemId!==input.itemId)throw httpError(409,'บาร์โค้ดนี้ผูกกับสินค้าอื่นแล้ว','barcode_conflict');
    const [row]=await db.insert(itemBarcodes).values({...input,updatedAt:new Date()}).onConflictDoUpdate({target:itemBarcodes.barcode,set:{itemId:input.itemId,unitsPerPack:input.unitsPerPack,updatedAt:new Date()}}).returning();
    res.json(row);
  }),
);

/** Replaces the whole list of custom fields. */
itemsRouter.put(
  '/fields',
  requirePermission('master.manage'),
  asyncHandler(async (req, res) => {
    const body = fieldsBody.parse(req.body);
    const keys = body.fields.map((f) => f.key);
    if (new Set(keys).size !== keys.length) throw httpError(400, 'คีย์ของฟิลด์ซ้ำกัน', 'duplicate_field_key');
    const db = getDb();
    await db.transaction(async (tx) => {
      await tx.delete(itemFields);
      if (body.fields.length) {
        await tx.insert(itemFields).values(
          body.fields.map((f, i) => ({ key: f.key, label: f.label, kind: f.kind, sortOrder: i })),
        );
      }
    });
    const rows = await db.select().from(itemFields).orderBy(asc(itemFields.sortOrder));
    res.json({ fields: rows });
  }),
);

itemsRouter.post(
  '/',
  requirePermission('master.manage'),
  asyncHandler(async (req, res) => {
    const input = itemBody.parse(req.body);
    await checkExtraKeys(input.extra);
    const db = getDb();
    const id = input.id ?? (await nextItemId());
    const [dup] = await db.select().from(items).where(eq(items.id, id));
    if (dup) throw httpError(409, `มีรหัสรายการ ${id} แล้ว`, 'item_duplicate');
    const now = new Date();
    const [row] = await db
      .insert(items)
      .values({
        id,
        name: input.name,
        category: input.category,
        unit: input.unit,
        code: input.code ?? null,
        extra: input.extra,
        active: input.active,
        status: input.status,
        createdAt: now,
        updatedAt: now,
      })
      .returning();
    res.status(201).json(row);
  }),
);

itemsRouter.put(
  '/:id',
  requirePermission('master.manage'),
  asyncHandler(async (req, res) => {
    const input = itemBody.partial().parse(req.body);
    if (input.extra) await checkExtraKeys(input.extra);
    const db = getDb();
    if (input.status === 'active') {
      const [cur] = await db.select().from(items).where(eq(items.id, req.params.id));
      const unit = input.unit ?? cur?.unit ?? '';
      if (!unit.trim()) throw httpError(400, 'ต้องกรอกหน่วยก่อนทำให้รายการนี้ใช้งานได้', 'unit_required');
    }
    const [row] = await db
      .update(items)
      .set({
        ...(input.name !== undefined ? { name: input.name } : {}),
        ...(input.category !== undefined ? { category: input.category } : {}),
        ...(input.unit !== undefined ? { unit: input.unit } : {}),
        ...(input.code !== undefined ? { code: input.code ?? null } : {}),
        ...(input.extra !== undefined ? { extra: input.extra } : {}),
        ...(input.active !== undefined ? { active: input.active } : {}),
        ...(input.status !== undefined ? { status: input.status } : {}),
        updatedAt: new Date(),
      })
      .where(eq(items.id, req.params.id))
      .returning();
    if (!row) throw httpError(404, 'ไม่พบรายการนี้', 'item_not_found');
    res.json(row);
  }),
);

/** What every box holds, keyed by box tag, for the box table. */
itemsRouter.get(
  '/boxes',
  requirePermission('box.view'),
  asyncHandler(async (_req, res) => {
    const rows = await getDb()
      .select({ tag: boxItems.boxTag, itemId: boxItems.itemId, qty: boxItems.qty, name: items.name, unit: items.unit })
      .from(boxItems)
      .innerJoin(items, eq(items.id, boxItems.itemId))
      .orderBy(asc(items.name));
    const byTag: Record<string, { itemId: string; qty: number; name: string; unit: string }[]> = {};
    for (const { tag, ...line } of rows) (byTag[tag] ??= []).push(line);
    res.json({ boxes: byTag });
  }),
);

/** The items a box holds right now, with names and units. */
itemsRouter.get(
  '/boxes/:tag',
  requirePermission('box.view'),
  asyncHandler(async (req, res) => {
    const db = getDb();
    const [box] = await db.select({ tag: boxes.tag }).from(boxes).where(eq(boxes.tag, req.params.tag));
    if (!box) throw httpError(404, 'ไม่พบกล่องนี้', 'box_not_found');
    const rows = await db
      .select({ itemId: boxItems.itemId, qty: boxItems.qty, name: items.name, unit: items.unit })
      .from(boxItems)
      .innerJoin(items, eq(items.id, boxItems.itemId))
      .where(eq(boxItems.boxTag, box.tag))
      .orderBy(asc(items.name));
    res.json({ tag: box.tag, items: rows });
  }),
);

const boxContentsBody = z.object({
  items: z
    .array(z.object({ itemId: z.string().trim().min(1).max(40), qty: z.number().int().min(0).max(100000) }))
    .max(200),
});

/**
 * Replaces what a box holds. A qty of 0 takes that item out. Items must exist
 * and be active; the change is written to the audit log.
 */
itemsRouter.put(
  '/boxes/:tag',
  requirePermission('box.update'),
  asyncHandler(async (req, res) => {
    const input = boxContentsBody.parse(req.body);
    const db = getDb();
    const tag = req.params.tag;
    const [box] = await db.select({ tag: boxes.tag }).from(boxes).where(eq(boxes.tag, tag));
    if (!box) throw httpError(404, 'ไม่พบกล่องนี้', 'box_not_found');
    if (new Set(input.items.map((i) => i.itemId)).size !== input.items.length) {
      throw httpError(400, 'รายการซ้ำในกล่องเดียวกัน', 'duplicate_item_line');
    }
    /* Only lines that put stock in are checked; a qty of 0 may take out an
       item that has since been switched off. */
    const ids = Array.from(new Set(input.items.filter((i) => i.qty > 0).map((i) => i.itemId)));
    if (ids.length) {
      const found = await db.select({ id: items.id, active: items.active }).from(items).where(inArray(items.id, ids));
      const missing = ids.filter((id) => !found.some((f) => f.id === id));
      if (missing.length) throw httpError(400, `ไม่พบรายการ ${missing.join(', ')}`, 'unknown_item');
      const inactive = found.filter((f) => !f.active).map((f) => f.id);
      if (inactive.length) throw httpError(400, `รายการ ${inactive.join(', ')} ถูกปิดใช้งานแล้ว`, 'inactive_item');
    }
    const before = await db.select({ itemId: boxItems.itemId, qty: boxItems.qty }).from(boxItems).where(eq(boxItems.boxTag, tag));
    await db.transaction(async (tx) => {
      await tx.delete(boxItems).where(eq(boxItems.boxTag, tag));
      const keep = input.items.filter((i) => i.qty > 0);
      if (keep.length) {
        await tx.insert(boxItems).values(keep.map((i) => ({ boxTag: tag, itemId: i.itemId, qty: i.qty, updatedAt: new Date() })));
      }
    });
    await writeAuditLog(db, {
      action: 'box_items_set',
      actor: req.user!.username,
      itemId: tag,
      itemName: `กล่อง ${tag}`,
      before,
      after: input.items.filter((i) => i.qty > 0),
    });
    res.json({ tag, items: input.items.filter((i) => i.qty > 0) });
  }),
);

/**
 * A purchase order by item: how many of each item it asks for, how many
 * boxes holding that item were already received against it, and what is
 * left. Counted from the receive events that name this PO, then from what
 * each of those boxes holds now.
 */
itemsRouter.get(
  '/po/:id/progress',
  requirePermission('box.view'),
  asyncHandler(async (req, res) => {
    const db = getDb();
    const [po] = await db.select().from(purchaseOrders).where(eq(purchaseOrders.id, req.params.id));
    if (!po) throw httpError(404, 'ไม่พบใบสั่งซื้อนี้', 'po_not_found');
    const lines = ((po.lines as { itemId?: string; qty: number }[]) ?? []).filter((l) => l.itemId);
    const evRows = await db.select({ data: events.data }).from(events);
    const tags = new Set<string>();
    const receivedAt = new Set<string>();
    for (const r of evRows) {
      const d = r.data as Record<string, unknown>;
      if (d.poId === po.id && d.dir === 'in-new') {
        if (typeof d.tag === 'string') tags.add(d.tag);
        if (typeof d.ts === 'string') receivedAt.add(d.ts);
      }
    }
    const held = tags.size
      ? await db.select({ itemId: boxItems.itemId, qty: boxItems.qty }).from(boxItems).where(inArray(boxItems.boxTag, Array.from(tags)))
      : [];
    const received = new Map<string, number>();
    for (const h of held) received.set(h.itemId, (received.get(h.itemId) ?? 0) + h.qty);
    const names = new Map((await db.select({ id: items.id, name: items.name, unit: items.unit, code: items.code }).from(items)).map((i) => [i.id, i]));
    res.json({
      id: po.id,
      supplier: po.supplier,
      poDate: po.poDate,
      poTime: po.poTime,
      deliveryPhoto: po.deliveryPhoto,
      receivedAt: Array.from(receivedAt).sort(),
      requestedBy: po.requestedBy,
      lines: lines.map((l) => {
        const got = received.get(l.itemId!) ?? 0;
        return {
          itemId: l.itemId,
          name: names.get(l.itemId!)?.name ?? l.itemId,
          unit: names.get(l.itemId!)?.unit ?? '',
          code: names.get(l.itemId!)?.code ?? null,
          qty: l.qty,
          received: got,
          remaining: Math.max(0, l.qty - got),
        };
      }),
    });
  }),
);

/**
 * Our own box codes, for boxes that arrive without any barcode. One call
 * reserves `count` consecutive codes (BX-000001, …) from a counter that only
 * moves forward, so two people receiving at once never get the same code.
 */
itemsRouter.post(
  '/box-codes',
  requirePermission('box.create'),
  asyncHandler(async (req, res) => {
    const { count } = z.object({ count: z.number().int().min(1).max(500) }).parse(req.body);
    const [row] = await getDb()
      .insert(sequences)
      .values({ name: 'box', value: count })
      .onConflictDoUpdate({ target: sequences.name, set: { value: sql`${sequences.value} + ${count}` } })
      .returning({ value: sequences.value });
    const last = row!.value;
    const codes = Array.from({ length: count }, (_, i) => 'BX-' + String(last - count + 1 + i).padStart(6, '0'));
    res.json({ codes });
  }),
);
