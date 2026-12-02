import { beforeAll, describe, expect, it } from 'vitest';
import request from 'supertest';
import { eq } from 'drizzle-orm';
import { getDb } from '../src/db/client.js';
import { activeSystem, boxes, events } from '../src/db/schema.js';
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

describe('what a box holds (Inventory only)', () => {
  beforeAll(async () => {
    await getDb().insert(boxes).values({ tag: 'BOX-ITM-1', type: 'BT-ITM', value: '0', status: 'warehouse' }).onConflictDoNothing();
  });

  it('puts items in a box and reads them back with names', async () => {
    const put = await api()
      .put('/api/items/boxes/BOX-ITM-1')
      .set(auth(ctx.token))
      .send({ items: [{ itemId: 'ITM-0002', qty: 12 }, { itemId: 'ITM-0001', qty: 0 }] });
    expect(put.status).toBe(200);
    const got = await api().get('/api/items/boxes/BOX-ITM-1').set(auth(ctx.token));
    expect(got.body.items).toEqual([{ itemId: 'ITM-0002', qty: 12, name: 'น้ำดื่ม', unit: '' }]);
  });

  it('replaces the contents and a qty of 0 takes an item out', async () => {
    await api().put('/api/items/boxes/BOX-ITM-1').set(auth(ctx.token)).send({ items: [{ itemId: 'ITM-0002', qty: 0 }] });
    const got = await api().get('/api/items/boxes/BOX-ITM-1').set(auth(ctx.token));
    expect(got.body.items).toEqual([]);
  });

  it('refuses unknown or inactive items, and a box that does not exist', async () => {
    expect((await api().put('/api/items/boxes/BOX-ITM-1').set(auth(ctx.token)).send({ items: [{ itemId: 'ITM-9999', qty: 1 }] })).status).toBe(400);
    expect((await api().put('/api/items/boxes/BOX-ITM-1').set(auth(ctx.token)).send({ items: [{ itemId: 'ITM-0001', qty: 1 }] })).status).toBe(400);
    expect((await api().put('/api/items/boxes/NO-SUCH').set(auth(ctx.token)).send({ items: [] })).status).toBe(404);
  });

  it('lists what every box holds, keyed by tag', async () => {
    await api().put('/api/items/boxes/BOX-ITM-1').set(auth(ctx.token)).send({ items: [{ itemId: 'ITM-0002', qty: 3 }] });
    const res = await api().get('/api/items/boxes').set(auth(ctx.token));
    expect(res.status).toBe(200);
    expect(res.body.boxes['BOX-ITM-1']).toEqual([{ itemId: 'ITM-0002', qty: 3, name: 'น้ำดื่ม', unit: '' }]);
  });

  it('is closed to other systems', async () => {
    await setSystem('full');
    expect((await api().get('/api/items/boxes').set(auth(ctx.token))).status).toBe(409);
    expect((await api().get('/api/items/boxes/BOX-ITM-1').set(auth(ctx.token))).status).toBe(409);
    await setSystem('inventory');
  });
});

describe('purchase order lines that name an item', () => {
  it('accepts an item line in Inventory and reads it back', async () => {
    await setSystem('inventory');
    const res = await api()
      .post('/api/purchase-orders')
      .set(auth(ctx.token))
      .send({ id: 'PO-ITM-1', supplier: 'ABC', lines: [{ itemId: 'ITM-0002', qty: 10 }] });
    expect(res.status).toBe(201);
    expect(res.body.lines).toEqual([{ itemId: 'ITM-0002', qty: 10 }]);
  });

  it('refuses an item line in any other system, and a line naming both', async () => {
    await setSystem('full');
    const other = await api()
      .post('/api/purchase-orders')
      .set(auth(ctx.token))
      .send({ id: 'PO-ITM-2', lines: [{ itemId: 'ITM-0002', qty: 1 }] });
    expect(other.status).toBe(409);
    await setSystem('inventory');
    const both = await api()
      .post('/api/purchase-orders')
      .set(auth(ctx.token))
      .send({ id: 'PO-ITM-3', lines: [{ itemId: 'ITM-0002', boxType: 'BT-PO', qty: 1 }] });
    expect(both.status).toBe(400);
  });
});

describe('what a PO still needs, by item', () => {
  it('counts the boxes received against the PO and what is left', async () => {
    await setSystem('inventory');
    await getDb().insert(boxes).values({ tag: 'BOX-ITM-2', type: 'BT-ITM', value: '0', status: 'warehouse' }).onConflictDoNothing();
    await api()
      .put('/api/items/boxes/BOX-ITM-2')
      .set(auth(ctx.token))
      .send({ items: [{ itemId: 'ITM-0002', qty: 4 }] });
    await getDb().insert(events).values({ data: { dir: 'in-new', poId: 'PO-ITM-1', tag: 'BOX-ITM-2', type: 'BT-ITM' } });
    const res = await api().get('/api/items/po/PO-ITM-1/progress').set(auth(ctx.token));
    expect(res.status).toBe(200);
    expect(res.body.lines).toEqual([
      { itemId: 'ITM-0002', name: 'น้ำดื่ม', unit: '', code: null, qty: 10, received: 4, remaining: 6 },
    ]);
  });
});

describe('barcodes a supplier puts on each pack', () => {
  it('pairs a barcode with an item and units per pack, and remembers it', async () => {
    await setSystem('inventory');
    const saved = await api()
      .post('/api/items/barcodes')
      .set(auth(ctx.token))
      .send({ barcode: 'PACK-900111', itemId: 'ITM-0001', unitsPerPack: 12 });
    expect(saved.status).toBe(200);
    expect(saved.body).toMatchObject({ barcode: 'PACK-900111', itemId: 'ITM-0001', unitsPerPack: 12 });
    const list = await api().get('/api/items/barcodes').set(auth(ctx.token));
    expect(list.body.barcodes).toContainEqual(expect.objectContaining({ barcode: 'PACK-900111', unitsPerPack: 12, name: expect.any(String) }));
  });

  it('refuses a barcode already paired to another item, and an unknown item', async () => {
    expect((await api().post('/api/items/barcodes').set(auth(ctx.token)).send({ barcode: 'PACK-900111', itemId: 'ITM-0002', unitsPerPack: 1 })).status).toBe(409);
    expect((await api().post('/api/items/barcodes').set(auth(ctx.token)).send({ barcode: 'PACK-900222', itemId: 'ITM-9999', unitsPerPack: 1 })).status).toBe(404);
  });

  it('keeps the delivery note photo on the order', async () => {
    await setSystem('inventory');
    const item = await api().post('/api/items').set(auth(ctx.token)).send({ name: 'รูปใบส่งของ' });
    const res = await api()
      .post('/api/purchase-orders')
      .set(auth(ctx.token))
      .send({ id: 'PO-PHOTO-1', lines: [{ itemId: item.body.id, qty: 1 }], deliveryPhoto: 'data:image/jpeg;base64,AAA' });
    expect(res.status).toBe(201);
    const progress = await api().get('/api/items/po/PO-PHOTO-1/progress').set(auth(ctx.token));
    expect(progress.body.deliveryPhoto).toBe('data:image/jpeg;base64,AAA');
  });
});


describe('draft items', () => {
  it('a draft needs a unit before it can be made active', async () => {
    await setSystem('inventory');
    const made = await api().post('/api/items').set(auth(ctx.token)).send({ name: 'ร่างทดสอบ', status: 'draft' });
    expect(made.status).toBe(201);
    expect(made.body.status).toBe('draft');
    const refused = await api().put(`/api/items/${made.body.id}`).set(auth(ctx.token)).send({ status: 'active' });
    expect(refused.status).toBe(400);
    const done = await api().put(`/api/items/${made.body.id}`).set(auth(ctx.token)).send({ status: 'active', unit: 'ชิ้น' });
    expect(done.status).toBe(200);
    expect(done.body).toMatchObject({ status: 'active', unit: 'ชิ้น' });
  });
});

describe('our own box codes', () => {
  it('hands out consecutive codes and never repeats them', async () => {
    await setSystem('inventory');
    const a = await api().post('/api/items/box-codes').set(auth(ctx.token)).send({ count: 3 });
    const b = await api().post('/api/items/box-codes').set(auth(ctx.token)).send({ count: 2 });
    expect(a.status).toBe(200);
    expect(a.body.codes).toHaveLength(3);
    expect(a.body.codes[0]).toMatch(/^BX-\d{6}$/);
    const all = [...a.body.codes, ...b.body.codes];
    expect(new Set(all).size).toBe(5);
    expect(Number(b.body.codes[0].slice(3))).toBe(Number(a.body.codes[2].slice(3)) + 1);
  });

  it('refuses a bad count and other systems', async () => {
    await setSystem('inventory');
    expect((await api().post('/api/items/box-codes').set(auth(ctx.token)).send({ count: 0 })).status).toBe(400);
    await setSystem('full');
    expect((await api().post('/api/items/box-codes').set(auth(ctx.token)).send({ count: 1 })).status).toBe(409);
    await setSystem('inventory');
  });
});
