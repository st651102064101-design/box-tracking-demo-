import { beforeAll, describe, expect, it } from 'vitest';
import request from 'supertest';
import { getDb } from '../src/db/client.js';
import { boxTypes } from '../src/db/schema.js';
import { auth, bootstrap, type TestCtx } from './helpers.js';

let ctx: TestCtx;
beforeAll(async () => {
  ctx = await bootstrap();
  await getDb().insert(boxTypes).values({ id: 'BT-PO', name: 'Crate PO', value: '450', dim: '60x40x32' });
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
