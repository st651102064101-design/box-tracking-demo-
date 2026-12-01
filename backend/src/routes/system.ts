import { Router } from 'express';
import { getDb } from '../db/client.js';
import { requireAuth } from '../middleware/auth.js';
import { asyncHandler } from '../middleware/error.js';
import { effectivePermissions } from '../lib/effectivePermissions.js';
import { SUPER_ADMIN_KEY } from '../lib/permissions.js';
import { clearMovementHistory, wipeSystem } from '../services/systemWipe.js';
import { writeAuditLog } from '../services/audit.js';
import { activeSystem, deviceKinds } from '../db/schema.js';
import { eq } from 'drizzle-orm';

export const systemRouter = Router();

/**
 * POST /api/system/wipe — deletes all operational data (boxes, gate/scan
 * history, customers, master data, transactions, logs, …) and every employee
 * except active Super Admin holders, whose profile is reset in place.
 *
 * Same gate as PUT /api/branding: checked against the caller's *role*
 * (`effective.key === SUPER_ADMIN_KEY`), not a permission string — this is
 * deliberately not something any permission grant can hand out, only the
 * role itself. The frontend hides the button for anyone else, but that is a
 * courtesy; this check is what actually stops a direct API call.
 */
systemRouter.post(
  '/movement-history/clear',
  requireAuth,
  asyncHandler(async (req, res) => {
    const effective = await effectivePermissions(req.user);
    if (effective.key !== SUPER_ADMIN_KEY) {
      return res.status(403).json({
        error: 'forbidden',
        message: 'เฉพาะผู้ดูแลระบบสูงสุดเท่านั้นที่ล้างประวัติการเคลื่อนไหวได้',
      });
    }
    const result = await clearMovementHistory(getDb());
    await writeAuditLog(getDb(), {
      action: 'movement_history_cleared',
      actor: req.user!.username,
      itemId: 'movement_history',
      itemName: 'RFID / LPR and inbound/outbound history',
      before: null,
      after: result,
    });
    res.json({ ok: true, ...result });
  }),
);

systemRouter.post(
  '/wipe',
  requireAuth,
  asyncHandler(async (req, res) => {
    const effective = await effectivePermissions(req.user);
    if (effective.key !== SUPER_ADMIN_KEY) {
      return res.status(403).json({
        error: 'forbidden',
        message: 'เฉพาะผู้ดูแลระบบสูงสุดเท่านั้นที่ล้างข้อมูลระบบทั้งหมดได้',
      });
    }
    const db = getDb();
    const result = await wipeSystem(db);
    /* Written after the transaction commits — audit_log itself was cleared
       inside it, so this is deliberately the first row of the fresh log. */
    await writeAuditLog(db, {
      action: 'system_wipe',
      actor: req.user!.username,
      itemId: 'system',
      itemName: 'Full System Wipe',
      before: null,
      after: { keptEmployeeIds: result.keptEmployeeIds },
    });
    res.json({ ok: true, keptEmployeeIds: result.keptEmployeeIds });
  }),
);

/** Systems the web picker can choose. Keep in step with frontend/public/systems.js. */
export const SYSTEM_IDS = ['gate1', 'gate2', 'gate3', 'rfidgate', 'inventory', 'full'] as const;
export type SystemId = (typeof SYSTEM_IDS)[number];

/** The one system the installation runs as — the web and every PDA read this. */
systemRouter.get(
  '/active',
  requireAuth,
  asyncHandler(async (_req, res) => {
    const [row] = await getDb().select().from(activeSystem).where(eq(activeSystem.id, 1));
    res.json({ systemId: row?.systemId ?? 'full', updatedBy: row?.updatedBy ?? null, updatedAt: row?.updatedAt ?? null });
  }),
);

systemRouter.put(
  '/active',
  requireAuth,
  asyncHandler(async (req, res) => {
    const systemId = String(req.body?.systemId ?? '');
    if (!(SYSTEM_IDS as readonly string[]).includes(systemId)) {
      return res.status(400).json({ error: 'invalid_system', message: 'ไม่รู้จักระบบนี้' });
    }
    const db = getDb();
    const username = req.user!.username;
    const now = new Date();
    await db
      .insert(activeSystem)
      .values({ id: 1, systemId, updatedBy: username, updatedAt: now })
      .onConflictDoUpdate({ target: activeSystem.id, set: { systemId, updatedBy: username, updatedAt: now } });
    res.json({ ok: true, systemId });
  }),
);

const DEVICE_KEYS = ['fx9600', 'lpr', 'pdaBarcode', 'pdaRfid'] as const;

/** Which hardware kinds this installation uses. Anyone signed in may read it. */
systemRouter.get(
  '/devices',
  requireAuth,
  asyncHandler(async (_req, res) => {
    const [row] = await getDb().select().from(deviceKinds).where(eq(deviceKinds.id, 1));
    res.json({
      fx9600: row?.fx9600 ?? true,
      lpr: row?.lpr ?? true,
      pdaBarcode: row?.pdaBarcode ?? true,
      pdaRfid: row?.pdaRfid ?? true,
    });
  }),
);

/** Saves the hardware kinds in use. Only the super admin changes this. */
systemRouter.put(
  '/devices',
  requireAuth,
  asyncHandler(async (req, res) => {
    const effective = await effectivePermissions(req.user);
    if (effective.key !== SUPER_ADMIN_KEY) {
      return res.status(403).json({ error: 'forbidden', message: 'เฉพาะผู้ดูแลระบบสูงสุดเท่านั้น' });
    }
    const body = req.body ?? {};
    const values: Record<string, boolean> = {};
    for (const key of DEVICE_KEYS) {
      if (typeof body[key] !== 'boolean') {
        return res.status(400).json({ error: 'invalid_devices', message: 'ค่าต้องเป็น true หรือ false' });
      }
      values[key] = body[key];
    }
    const username = req.user!.username;
    const now = new Date();
    await getDb()
      .insert(deviceKinds)
      .values({ id: 1, ...values, updatedBy: username, updatedAt: now })
      .onConflictDoUpdate({ target: deviceKinds.id, set: { ...values, updatedBy: username, updatedAt: now } });
    res.json({ ok: true, ...values });
  }),
);

export default systemRouter;
