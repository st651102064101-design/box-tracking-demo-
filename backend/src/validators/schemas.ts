import { z } from 'zod';

/* ─── auth ─────────────────────────────────────────────────────────────────*/
export const loginSchema = z.object({
  username: z.string().min(1, 'กรุณากรอกชื่อผู้ใช้'),
  password: z.string().min(1, 'กรุณากรอกรหัสผ่าน'),
});

export const registerSchema = z.object({
  username: z.string().min(3, 'ชื่อผู้ใช้อย่างน้อย 3 ตัวอักษร'),
  password: z.string().min(6, 'รหัสผ่านอย่างน้อย 6 ตัวอักษร'),
  name: z.string().min(1, 'กรุณากรอกชื่อ'),
  // Required so "ลืมรหัสผ่าน?" always has somewhere to send the reset link —
  // accounts created before this existed just won't have one on file yet.
  email: z.string().trim().email('อีเมลไม่ถูกต้อง').max(254, 'อีเมลยาวเกินไป'),
  // No `role` here: every self-registration starts as 'staff', promoted only
  // via the admin-only PATCH /api/auth/users/:id/role endpoint.
});

export const linkEmployeeSchema = z.object({
  userId: z.number().int().positive().nullable(),
});

export const updateRoleSchema = z.object({
  role: z.enum(['admin', 'staff', 'viewer']),
});

/* ─── full application state (the localStorage `S` snapshot) ────────────────
 * Deliberately permissive: the legacy UI is the source of truth for the exact
 * shape of every record, so we accept it verbatim and never reject valid data.
 * Typed columns are extracted best-effort on the server side. */
const record = z.record(z.any());
const locationRecord = z.record(
  z.object({ rack: z.string().trim().min(1, 'Location rack is required') }).passthrough(),
);
export const stateSchema = z.object({
  boxes: record.optional().default({}),
  customers: record.optional().default({}),
  boxtypes: record.optional().default({}),
  warehouses: record.optional().default({}),
  gates: record.optional().default({}),
  events: z.array(z.any()).optional().default([]),
  cfg: z
    .object({
      agingDays: z.number().optional(),
      boxValue: z.number().optional(),
      lostMode: z.string().optional(),
      putawayEnabled: z.boolean().optional(),
    })
    .passthrough()
    .optional()
    .default({}),
  seq: z.record(z.number()).optional().default({}),
  vehicles: record.optional().default({}),
  putaway: record.optional().default({}),
  doRecords: record.optional().default({}),
  employees: record.optional().default({}),
  locations: locationRecord.optional().default({}),
  inventory: record.optional().default({}),
  auditLog: z.array(z.any()).optional().default([]),
  /** Box tags the page knew when it made this snapshot — see keepNewerMovements. */
  baseTags: z.array(z.string()).optional(),
  /** Restoring a backup on purpose: newer data is meant to be replaced. */
  restore: z.boolean().optional(),
});
export type StatePayload = z.infer<typeof stateSchema>;

/* ─── master-data CRUD (representative, strictly typed) ─────────────────────*/
export const boxTypeSchema = z.object({
  id: z.string().min(1),
  name: z.string().min(1),
  unit: z.string().nullish(),
  value: z.number().nullable().optional(),
  dim: z.string().nullish(),
});

export const customerSchema = z.object({
  id: z.string().min(1),
  name: z.string().min(1),
  addr: z.string().nullish(),
  contact: z.string().nullish(),
  lineUserId: z.string().trim().max(64).nullish(),
  contactEmail: z.string().trim().email().max(254).nullish(),
  returnDays: z.number().int().nonnegative().nullish(),
  kind: z.enum(['customer', 'supplier', 'both']).nullish(),
  draft: z.boolean().nullish(),
});
export const firstSetupSchema = z.object({
  name: z.string().trim().min(1, 'กรุณากรอกชื่อ').max(160),
  email: z.string().trim().email('อีเมลไม่ถูกต้อง').max(254),
  username: z.string().trim().regex(/^EMP-[0-9]+$/i, 'Username ต้องเป็นรหัสพนักงาน เช่น EMP-001'),
  password: z.string().min(10, 'รหัสผ่านต้องมีอย่างน้อย 10 ตัวอักษร').regex(/[a-z]/, 'ต้องมีตัวพิมพ์เล็ก').regex(/[A-Z]/, 'ต้องมีตัวพิมพ์ใหญ่').regex(/[0-9]/, 'ต้องมีตัวเลข').regex(/[^A-Za-z0-9]/, 'ต้องมีอักขระพิเศษ'),
  phone: z.string().optional().default(''), position: z.string().optional().default(''),
  department: z.string().optional().default(''), warehouse: z.string().optional().default(''),
});

/* ─── gate operations ──────────────────────────────────────────────────────*/
export const gateOutSchema = z.object({
  tags: z.array(z.string().min(1)).min(1, 'ต้องมีอย่างน้อย 1 กล่อง'),
  customer: z.string().min(1, 'ต้องระบุลูกค้า'),
  gate: z.number().int().positive(),
  doNo: z.string().optional(),
  po: z.string().optional(),
  /** Employee master id (EMP-xxxx) of the operator who scanned this batch. */
  employeeId: z.string().optional(),
  recorder: z.string().optional(),
  plate: z.string().optional(),
  driver: z.string().optional(),
  vehicleType: z.string().optional(),
  /** Which client sent this — 'web' (PC) or 'pda' (handheld). Never defaulted server-side. */
  platform: z.enum(['web', 'pda']).optional(),
});

/* ─── RFID tag association ─────────────────────────────────────────────────*/
const HEX = /^[0-9A-Fa-f]+$/;
export const rfidAssociateSchema = z.object({
  /** Optional: the MC3390R never reports a TID during inventory, and reading
   *  one explicitly means halting the inventory, so the PDA commissions tags
   *  by EPC alone. Still accepted from any client that does have one. */
  rfidTid: z.string().regex(HEX, 'TID ต้องเป็นเลขฐาน 16').min(8).optional(),
  rfidEpc: z.string().regex(HEX, 'EPC ต้องเป็นเลขฐาน 16').min(8),
  /** Must be set explicitly to overwrite a box that already carries a tag —
   *  the "damaged tag, put on a new one" flow. Omitted/false on a box with
   *  no tag yet just associates normally. */
  replace: z.boolean().optional().default(false),
});

/** Where a Gate In batch lands on the shelf, when the operator chose one —
 *  omitted entirely means "leave it wherever it already was" (the pending-
 *  putaway holding pattern, and the only behavior gateIn had before this
 *  existed). `wh` isn't part of this — the box's own gate already implies
 *  the warehouse, same as every other location the box ever gets. */
export const gateInLocationSchema = z.object({
  zone: z.string().trim().optional().default(''),
  rack: z.string().trim().optional().default(''),
  shelf: z.string().trim().optional().default(''),
  slot: z.string().trim().optional().default(''),
});

/* Location Master CRUD accepts the database-shaped record, including its code. */
export const locationSchema = z.object({
  code: z.string().min(1),
  wh: z.string().nullish(), zone: z.string().nullish(), rack: z.string().nullish(),
  shelf: z.string().nullish(), slot: z.string().nullish(), type: z.string().nullish(),
  note: z.string().nullish(),
});

export const gateInSchema = z.object({
  tags: z.array(z.string().min(1)).min(1, 'ต้องมีอย่างน้อย 1 กล่อง'),
  gate: z.number().int().positive(),
  /** Employee master id (EMP-xxxx) of the operator who scanned this batch. */
  employeeId: z.string().optional(),
  recorder: z.string().optional(),
  plate: z.string().optional(),
  driver: z.string().optional(),
  vehicleType: z.string().optional(),
  /** Per-tag condition an operator flagged while scanning this batch in —
   *  a box marked here lands on 'hold' or 'damage' instead of 'warehouse',
   *  same statuses legacy.html's own box list already filters by. Any tag
   *  not present here is assumed fine and goes straight to 'warehouse'. */
  conditions: z.record(z.string(), z.enum(['hold', 'damage'])).optional(),
  /** One shelf position applied to every tag in this batch that actually
   *  lands on 'warehouse' (not hold/damage) — the PDA's three-way choice at
   *  Gate In: a system-suggested empty shelf, a spot the operator picked by
   *  hand, or omitted to leave the batch in the pending-putaway holding
   *  pattern for later. See services/gate.ts's gateIn for how it's applied. */
  location: gateInLocationSchema.optional(),
  /** Which client sent this — 'web' (PC) or 'pda' (handheld). Never defaulted server-side. */
  platform: z.enum(['web', 'pda']).optional(),
  /** 'return' = the Return screen: only boxes that are out (or lost) come
   *  back this way; never-received ones belong to Receive. Omitted keeps the
   *  older accept-both behaviour for readers and integrations. */
  kind: z.literal('return').optional(),
});

/** POST /api/gate/receive — new goods. An unknown barcode is registered. */
export const gateReceiveSchema = z.object({
  tags: z.array(z.string().min(1)).max(500).default([]),
  /** Unbound RFID tags to take in: each is bound to a box. Without a code the
   *  server names the box next in the running sequence. */
  items: z
    .array(z.object({
      epc: z.string().trim().regex(/^[0-9a-fA-F]{8,128}$/, 'EPC ต้องเป็นเลขฐาน 16'),
      code: z.string().trim().min(1).max(64).optional(),
    }))
    .max(500)
    .default([]),
  gate: z.number().int().positive(),
  boxType: z.string().trim().optional(),
  supplier: z.string().trim().max(160).optional(),
  poId: z.string().trim().max(64).optional(),
  employeeId: z.string().optional(),
  recorder: z.string().optional(),
  plate: z.string().optional(),
  driver: z.string().optional(),
  platform: z.enum(['web', 'pda']).optional(),
}).refine((v) => v.tags.length + v.items.length > 0, { message: 'ต้องมีอย่างน้อย 1 กล่อง' });

/* ─── ตรวจนับ (cycle count) ────────────────────────────────────────────────*/
export const cycleCountOpenSchema = z.object({
  wh: z.string().trim().min(1, 'ต้องระบุคลัง'),
  /** Empty string = count the whole warehouse, not one zone. */
  zone: z.string().trim().optional().default(''),
});

export const cycleCountScanSchema = z.object({
  /** A batch, not one tag per request: an RFID sweep produces tags far faster
   *  than a round trip per read could keep up with, and the PDA already
   *  de-duplicates locally before posting. Barcodes just send arrays of one. */
  tags: z.array(z.string().trim().min(1)).min(1, 'ต้องมีอย่างน้อย 1 รหัส'),
});
