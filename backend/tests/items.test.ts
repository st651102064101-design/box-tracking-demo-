import { beforeAll, describe, expect, it } from 'vitest';
import request from 'supertest';
import { eq } from 'drizzle-orm';
import { getDb } from '../src/db/client.js';
import { activeSystem } from '../src/db/schema.js';
import { auth, bootstrap, type TestCtx } from './helpers.js';

let ctx: TestCtx;

async function setSystem(systemId: string) {
  await getDb()
    .insert(activeSystem)
    .values({ id: 1, systemId })
    .onConflictDoUpdate({ target: activeSystem.id, set: { systemId } });
}

beforeAll(async () => {
  ctx = await bootstrap();
  await setSystem('inventory');
});

const api = () => request(ctx.app);

describe('items (Inventory system only)', () => {
  it('creates an item with a generated id and reads it back', async () => {
    const res = await api().post('/api/items').set(auth(ctx.token)).send({ name: 'ยาพารา', category: 'ยา', unit: 'แผง' });
    expect(res.status).toBe(201);
    expect(res.body).toMatchObject({ id: 'ITM-0001', name: 'ยาพารา', category: 'ยา', unit: 'แผง', active: true });
    const list = await api().get('/api/items').set(auth(ctx.token));
    expect(list.body.items.map((i: { id: string }) => i.id)).toContain('ITM-0001');
  });

  it('numbers the next item after the highest existing one', async () => {
    const res = await api().post('/api/items').set(auth(ctx.token)).send({ name: 'น้ำดื่ม' });
    expect(res.body.id).toBe('ITM-0002');
  });

  it('updates an item', async () => {
    const res = await api().put('/api/items/ITM-0001').set(auth(ctx.token)).send({ name: 'พาราเซตามอล 500 mg', active: false });
    expect(res.status).toBe(200);
    expect(res.body).toMatchObject({ name: 'พาราเซตามอล 500 mg', active: false });
  });

  it('refuses a duplicate id and an empty name', async () => {
    expect((await api().post('/api/items').set(auth(ctx.token)).send({ id: 'ITM-0002', name: 'x' })).status).toBe(409);
    expect((await api().post('/api/items').set(auth(ctx.token)).send({ name: '  ' })).status).toBe(400);
  });

  it('accepts only custom fields the customer has defined', async () => {
    expect((await api().post('/api/items').set(auth(ctx.token)).send({ name: 'ยาแก้ไอ', extra: { lot_no: 'A1' } })).status).toBe(400);
    const fields = await api()
      .put('/api/items/fields')
      .set(auth(ctx.token))
      .send({ fields: [{ key: 'expiry_date', label: 'วันหมดอายุ', kind: 'date' }, { key: 'lot_no', label: 'ล็อต' }] });
    expect(fields.status).toBe(200);
    expect(fields.body.fields.map((f: { key: string }) => f.key)).toEqual(['expiry_date', 'lot_no']);
    const ok = await api()
      .post('/api/items')
      .set(auth(ctx.token))
      .send({ name: 'ยาแก้ไอ', extra: { lot_no: 'A1', expiry_date: '2027-06-30' } });
    expect(ok.status).toBe(201);
    expect(ok.body.extra).toEqual({ lot_no: 'A1', expiry_date: '2027-06-30' });
  });

  it('refuses duplicate custom field keys', async () => {
    const res = await api()
      .put('/api/items/fields')
      .set(auth(ctx.token))
      .send({ fields: [{ key: 'lot_no', label: 'a' }, { key: 'lot_no', label: 'b' }] });
    expect(res.status).toBe(400);
  });

  it('is closed to every other system, which keep their behaviour', async () => {
    await setSystem('full');
    const res = await api().get('/api/items').set(auth(ctx.token));
    expect(res.status).toBe(409);
    expect(res.body.error ?? res.body.code).toBeDefined();
    const other = await api().get('/api/purchase-orders').set(auth(ctx.token));
    expect(other.status).toBe(200);
    await setSystem('inventory');
  });

  it('keeps the active-system row it was given', async () => {
    const [row] = await getDb().select().from(activeSystem).where(eq(activeSystem.id, 1));
    expect(row.systemId).toBe('inventory');
  });
});
