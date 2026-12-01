import { beforeAll, describe, expect, it } from 'vitest';
import request from 'supertest';
import { getDb } from '../src/db/client.js';
import { activeSystem, boxTypes, gates, warehouses } from '../src/db/schema.js';
import { auth, bootstrap, type TestCtx } from './helpers.js';

let ctx: TestCtx;
beforeAll(async () => {
  ctx = await bootstrap();
  const db = getDb();
  await db.insert(boxTypes).values({ id: 'BT-PO', name: 'Crate PO', value: '450', dim: '60x40x32' });
  await db.insert(warehouses).values({ id: 'WH-PO', name: 'PO warehouse' });
  await db.insert(gates).values({ gateNo: 77, warehouseId: 'WH-PO' });
});

const create = (body: object) => request(ctx.app).post('/api/purchase-orders').set(auth(ctx.token)).send(body);

describe('purchase orders', () => {
  it('creates an open order and reads it back', async () => {
    const res = await create({ id: 'PO-2026-001', supplier: 'ACME', poDate: '2026-12-01', lines: [{ boxType: 'BT-PO', qty: 20 }] });
    expect(res.status).toBe(201);
    expect(res.body).toMatchObject({ id: 'PO-2026-001', status: 'open', supplier: 'ACME', lines: [{ boxType: 'BT-PO', qty: 20 }] });
    const got = await request(ctx.app).get('/api/purchase-orders/PO-2026-001').set(auth(ctx.token));
    expect(got.body.supplier).toBe('ACME');
  });

  it('keeps the time the order was raised and who asked for it', async () => {
    const res = await create({ id: 'PO-2026-010', poDate: '2026-12-01', poTime: '09:45', requestedBy: 'สมชาย', lines: [{ boxType: 'BT-PO', qty: 5 }] });
    expect(res.status).toBe(201);
    expect(res.body).toMatchObject({ poTime: '09:45', requestedBy: 'สมชาย' });
  });

  it('refuses a malformed time', async () => {
    const res = await create({ id: 'PO-2026-011', poTime: '9am', lines: [{ boxType: 'BT-PO', qty: 5 }] });
    expect(res.status).toBe(400);
  });

  it('refuses a duplicate number', async () => {
    const res = await create({ id: 'PO-2026-001', lines: [{ boxType: 'BT-PO', qty: 1 }] });
    expect(res.status).toBe(409);
  });

  it('refuses an unknown box type and a zero quantity', async () => {
    expect((await create({ id: 'PO-X1', lines: [{ boxType: 'NOPE', qty: 1 }] })).status).toBe(400);
    expect((await create({ id: 'PO-X2', lines: [{ boxType: 'BT-PO', qty: 0 }] })).status).toBe(400);
    expect((await create({ id: 'PO-X3', lines: [] })).status).toBe(400);
  });

  it('lists open orders and closes one once', async () => {
    const close = await request(ctx.app).post('/api/purchase-orders/PO-2026-001/close').set(auth(ctx.token));
    expect(close.body.status).toBe('closed');
    const again = await request(ctx.app).post('/api/purchase-orders/PO-2026-001/close').set(auth(ctx.token));
    expect(again.status).toBe(409);
    const open = await request(ctx.app).get('/api/purchase-orders?status=open').set(auth(ctx.token));
    expect(open.body.items.find((p: any) => p.id === 'PO-2026-001')).toBeUndefined();
  });
});

describe('receiving against a purchase order', () => {
  it('reports what is still due, what is over, and what is not on the order', async () => {
    await request(ctx.app).post('/api/purchase-orders').set(auth(ctx.token))
      .send({ id: 'PO-CHK', supplier: 'ACME', lines: [{ boxType: 'BT-PO', qty: 2 }] });
    const recv = (tags: string[]) => request(ctx.app).post('/api/gate/receive').set(auth(ctx.token))
      .send({ gate: 77, tags, boxType: 'BT-PO', poId: 'PO-CHK', employeeId: undefined });

    const first = await recv(['CHK-1']);
    expect(first.status).toBe(200);
    expect(first.body.po.lines[0]).toMatchObject({ qty: 2, received: 1, remaining: 1 });

    const second = await recv(['CHK-2', 'CHK-3']);
    expect(second.body.po.lines[0]).toMatchObject({ qty: 2, received: 3, remaining: 0 });
    expect(second.body.po.over).toEqual([{ boxType: 'BT-PO', count: 1 }]);
  });

  it('refuses a closed order', async () => {
    await request(ctx.app).post('/api/purchase-orders/PO-CHK/close').set(auth(ctx.token));
    const res = await request(ctx.app).post('/api/gate/receive').set(auth(ctx.token))
      .send({ gate: 77, tags: ['CHK-9'], boxType: 'BT-PO', poId: 'PO-CHK' });
    expect(res.status).toBe(409);
  });
});

describe('receiving in Inventory needs a purchase order', () => {
  const setSystem = (systemId: string) =>
    getDb().insert(activeSystem).values({ id: 1, systemId }).onConflictDoUpdate({ target: activeSystem.id, set: { systemId } });
  const receive = (body: object) => request(ctx.app).post('/api/gate/receive').set(auth(ctx.token)).send(body);

  it('refuses without one, accepts with an open one, and leaves other systems as they were', async () => {
    await setSystem('inventory');
    const refused = await receive({ tags: ['PO-REQ-1'], gate: 77, boxType: 'BT-PO' });
    expect(refused.status).toBe(400);
    const boxes = await request(ctx.app).get('/api/boxes/PO-REQ-1').set(auth(ctx.token));
    expect(boxes.status).toBe(404);
    await create({ id: 'PO-REQ-OPEN', lines: [{ boxType: 'BT-PO', qty: 1 }] });
    expect((await receive({ tags: ['PO-REQ-1'], gate: 77, boxType: 'BT-PO', poId: 'PO-REQ-OPEN' })).status).toBe(200);
    await setSystem('full');
    expect((await receive({ tags: ['PO-REQ-2'], gate: 77, boxType: 'BT-PO' })).status).toBe(200);
  });
});
