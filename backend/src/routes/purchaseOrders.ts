import { Router } from 'express';
import { z } from 'zod';
import { and, desc, eq, inArray } from 'drizzle-orm';
import { getDb } from '../db/client.js';
import { activeSystem, boxTypes, items, purchaseOrders } from '../db/schema.js';
import { asyncHandler, httpError } from '../middleware/error.js';
import { requireAuth, requirePermission } from '../middleware/auth.js';

/**
 * Purchase orders: what a supplier should deliver, by box type and quantity.
 * Receiving is checked against these (a later step); here they are only kept.
 */
export const purchaseOrdersRouter = Router();
purchaseOrdersRouter.use(requireAuth);

/** A line is either a box type (every system) or an item (Inventory only). */
const lineSchema = z
  .object({
    boxType: z.string().trim().min(1).optional(),
    itemId: z.string().trim().min(1).max(40).optional(),
    qty: z.number().int().positive().max(100000),
  })
  .refine((l) => Boolean(l.boxType) !== Boolean(l.itemId), 'ระบุประเภทกล่องหรือรายการอย่างใดอย่างหนึ่ง');

const poSchema = z.object({
  id: z.string().trim().min(1).max(64),
  supplier: z.string().trim().max(160).default(''),
  poDate: z.string().regex(/^\d{4}-\d{2}-\d{2}$/, 'วันที่ต้องเป็น YYYY-MM-DD').optional(),
  poTime: z.string().regex(/^\d{2}:\d{2}$/, 'เวลาต้องเป็น HH:MM').optional(),
  requestedBy: z.string().trim().max(120).default(''),
  deliveryPhoto: z.string().max(1_500_000).optional(),
  lines: z.array(lineSchema).min(1, 'ต้องมีอย่างน้อย 1 รายการ').max(200),
});

/** Every box type named by a line must exist and not be deleted. */
async function requireKnownTypes(db: ReturnType<typeof getDb>, lines: { boxType?: string }[]) {
  const ids = Array.from(new Set(lines.map((l) => l.boxType).filter((v): v is string => Boolean(v))));
  for (const id of ids) {
    const [t] = await db.select().from(boxTypes).where(eq(boxTypes.id, id));
    if (!t || t.deletedAt) throw httpError(400, `ไม่พบประเภทกล่อง ${id} ในระบบ`, 'unknown_box_type');
  }
}

/** Item lines need the Inventory system, and every item must exist and be on. */
async function requireKnownItems(db: ReturnType<typeof getDb>, lines: { itemId?: string }[]) {
  const ids = Array.from(new Set(lines.map((l) => l.itemId).filter((v): v is string => Boolean(v))));
  if (!ids.length) return;
  const [sys] = await db.select().from(activeSystem).where(eq(activeSystem.id, 1));
  if ((sys?.systemId ?? 'full') !== 'inventory') {
    throw httpError(409, 'ระบบนี้ไม่ได้ใช้รายการสินค้า', 'not_inventory_system');
  }
  const found = await db.select().from(items).where(inArray(items.id, ids));
  for (const id of ids) {
    const it = found.find((f) => f.id === id);
    if (!it) throw httpError(400, `ไม่พบรายการ ${id}`, 'unknown_item');
    if (!it.active) throw httpError(400, `รายการ ${id} ถูกปิดใช้งานแล้ว`, 'inactive_item');
  }
}

purchaseOrdersRouter.get(
  '/',
  asyncHandler(async (req, res) => {
    const db = getDb();
    const status = typeof req.query.status === 'string' ? req.query.status : '';
    const rows = await db
      .select()
      .from(purchaseOrders)
      .where(status ? eq(purchaseOrders.status, status) : undefined)
      .orderBy(desc(purchaseOrders.createdAt));
    res.json({ items: rows });
  }),
);

purchaseOrdersRouter.get(
  '/:id',
  asyncHandler(async (req, res) => {
    const [row] = await getDb().select().from(purchaseOrders).where(eq(purchaseOrders.id, req.params.id));
    if (!row) throw httpError(404, 'ไม่พบใบสั่งซื้อนี้', 'po_not_found');
    res.json(row);
  }),
);

purchaseOrdersRouter.post(
  '/',
  requirePermission('master.manage'),
  asyncHandler(async (req, res) => {
    const input = poSchema.parse(req.body);
    const db = getDb();
    const [dup] = await db.select().from(purchaseOrders).where(eq(purchaseOrders.id, input.id));
    if (dup) throw httpError(409, `มีเลขใบสั่งซื้อ ${input.id} แล้ว`, 'po_duplicate');
    await requireKnownTypes(db, input.lines);
    await requireKnownItems(db, input.lines);
    const now = new Date();
    const [row] = await db
      .insert(purchaseOrders)
      .values({
        id: input.id,
        supplier: input.supplier,
        poDate: input.poDate ?? null,
        poTime: input.poTime ?? null,
        requestedBy: input.requestedBy,
        status: 'open',
        lines: input.lines,
        deliveryPhoto: input.deliveryPhoto ?? null,
        createdBy: req.user!.username,
        createdAt: now,
        updatedAt: now,
      })
      .returning();
    res.status(201).json(row);
  }),
);

/** Closing is the operator's call once the delivery is complete or abandoned. */
purchaseOrdersRouter.post(
  '/:id/close',
  requirePermission('master.manage'),
  asyncHandler(async (req, res) => {
    const db = getDb();
    const [row] = await db
      .update(purchaseOrders)
      .set({ status: 'closed', updatedAt: new Date() })
      .where(and(eq(purchaseOrders.id, req.params.id), eq(purchaseOrders.status, 'open')))
      .returning();
    if (!row) throw httpError(409, 'ใบสั่งซื้อนี้ไม่อยู่ในสถานะเปิด หรือไม่พบ', 'po_not_open');
    res.json(row);
  }),
);

export default purchaseOrdersRouter;
