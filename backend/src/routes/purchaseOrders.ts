import { Router } from 'express';
import { z } from 'zod';
import { and, desc, eq } from 'drizzle-orm';
import { getDb } from '../db/client.js';
import { boxTypes, purchaseOrders } from '../db/schema.js';
import { asyncHandler, httpError } from '../middleware/error.js';
import { requireAuth, requirePermission } from '../middleware/auth.js';

/**
 * Purchase orders: what a supplier should deliver, by box type and quantity.
 * Receiving is checked against these (a later step); here they are only kept.
 */
export const purchaseOrdersRouter = Router();
purchaseOrdersRouter.use(requireAuth);

const lineSchema = z.object({
  boxType: z.string().trim().min(1),
  qty: z.number().int().positive().max(100000),
});

const poSchema = z.object({
  id: z.string().trim().min(1).max(64),
  supplier: z.string().trim().max(160).default(''),
  poDate: z.string().regex(/^\d{4}-\d{2}-\d{2}$/, 'วันที่ต้องเป็น YYYY-MM-DD').optional(),
  poTime: z.string().regex(/^\d{2}:\d{2}$/, 'เวลาต้องเป็น HH:MM').optional(),
  requestedBy: z.string().trim().max(120).default(''),
  lines: z.array(lineSchema).min(1, 'ต้องมีอย่างน้อย 1 รายการ').max(200),
});

/** Every box type named by a line must exist and not be deleted. */
async function requireKnownTypes(db: ReturnType<typeof getDb>, lines: { boxType: string }[]) {
  const ids = Array.from(new Set(lines.map((l) => l.boxType)));
  for (const id of ids) {
    const [t] = await db.select().from(boxTypes).where(eq(boxTypes.id, id));
    if (!t || t.deletedAt) throw httpError(400, `ไม่พบประเภทกล่อง ${id} ในระบบ`, 'unknown_box_type');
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
