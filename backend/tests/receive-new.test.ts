import { beforeAll, describe, expect, it } from 'vitest';
import request from 'supertest';
import { eq, inArray } from 'drizzle-orm';
import { getDb } from '../src/db/client.js';
import { boxes, boxTypes, events, gates, warehouses } from '../src/db/schema.js';
import { auth, bootstrap, type TestCtx } from './helpers.js';

let ctx: TestCtx;
const box = (tag: string, status: string) => ({
  tag, type: 'BT-R', status, labeled: true, location: {}, history: [],
  data: { tag, type: 'BT-R', status, labeled: true, location: {}, history: [] },
});

beforeAll(async () => {
  ctx = await bootstrap();
  const db = getDb();
  await db.insert(warehouses).values({ id: 'WH-R', name: 'Receiving' });
  await db.insert(gates).values({ gateNo: 91, warehouseId: 'WH-R' });
  await db.insert(boxTypes).values({ id: 'BT-R', name: 'Crate', value: '450', dim: '60x40x32' });
  await db.insert(boxes).values([box('PEND-1', 'pending'), box('OUT-1', 'out'), box('OUT-2', 'out'), box('IN-1', 'warehouse'), box('PEND-2', 'pending')]);
});

const send = (path: string, body: object) =>
  request(ctx.app).post(`/api/gate/${path}`).set(auth(ctx.token)).send({ gate: 91, ...body });
const row = async (tag: string) => (await getDb().select().from(boxes).where(eq(boxes.tag, tag)))[0];

describe('receiving new boxes', () => {
  it('registers an unknown barcode and takes it in, awaiting putaway', async () => {
    const res = await send('receive', { tags: ['new-001', 'PEND-1'], boxType: 'BT-R', supplier: 'ACME' });
    expect(res.status).toBe(200);
    expect(res.body).toMatchObject({ count: 2, created: ['new-001'], rejected: [] });

    const made = await row('new-001');
    expect(made).toMatchObject({ status: 'warehouse', type: 'BT-R', labeled: true, slotId: null });
    expect(made.location).toMatchObject({ wh: 'WH-R', zone: '', rack: '' });
    expect((made.data as any).history.at(-1)).toMatchObject({ dir: 'in-new', supplier: 'ACME', wh: 'WH-R' });
    expect((await row('PEND-1')).status).toBe('warehouse');
    const logged = await getDb().select().from(events);
    expect(logged.filter((e) => (e.data as any).dir === 'in-new')).toHaveLength(2);
  });

  it('does not duplicate a box that differs only by letter case', async () => {
    const res = await send('receive', { tags: ['NEW-001'], boxType: 'BT-R' });
    expect(res.status).toBe(409);
    expect(res.body.error).toBe('not_new_box');
  });

  it('refuses a returning box and changes nothing in the batch', async () => {
    const res = await send('receive', { tags: ['NEW-002', 'OUT-1'], boxType: 'BT-R' });
    expect(res.status).toBe(409);
    expect(res.body.message).toContain('OUT-1');
    expect(await row('NEW-002')).toBeUndefined();
  });

  it('needs a box type to register an unknown barcode', async () => {
    const res = await send('receive', { tags: ['NEW-003'] });
    expect(res.status).toBe(400);
    expect(res.body.error).toBe('box_type_required');
  });

  it('reads a text EPC as its barcode and refuses a numeric one', async () => {
    const hex = Buffer.from('NEW-004').toString('hex').padStart(24, '0');
    const res = await send('receive', { tags: [hex, 'E20000000000000000000301'], boxType: 'BT-R' });
    expect(res.status).toBe(200);
    expect(res.body.created).toEqual(['NEW-004']);
    expect(res.body.rejected).toEqual(['E20000000000000000000301']);
  });
});

describe('returns are separate from receiving', () => {
  it('takes back a box that was out', async () => {
    const res = await send('in', { tags: ['OUT-2'], kind: 'return' });
    expect(res.status).toBe(200);
  });

  it('refuses a never-received box on the return screen', async () => {
    const res = await send('in', { tags: ['PEND-2'], kind: 'return' });
    expect(res.status).toBe(409);
    expect(res.body.error).toBe('not_a_return');
    const rows = await getDb().select().from(boxes).where(inArray(boxes.tag, ['PEND-2']));
    expect(rows[0].status).toBe('pending');
  });
});

describe('receiving unbound RFID tags', () => {
  const A = 'E2000000000000000000A001';
  const B = 'E2000000000000000000A002';
  const C = 'E2000000000000000000A003';

  it('binds a tag to a scanned name and numbers the rest on', async () => {
    await getDb().insert(boxes).values(box('box-041', 'warehouse'));
    const res = await send('receive', { items: [{ epc: A }, { epc: B.toLowerCase(), code: 'crate-A' }, { epc: C }], boxType: 'BT-R' });
    expect(res.status).toBe(200);
    expect(res.body.count).toBe(3);
    expect(res.body.bound).toEqual(expect.arrayContaining([
      { tag: 'box-042', epc: A }, { tag: 'crate-A', epc: B }, { tag: 'box-043', epc: C },
    ]));
    expect(await row('box-042')).toMatchObject({ rfidEpc: A, status: 'warehouse' });
    expect(((await row('crate-A')).data as any).rfidEpc).toBe(B);
  });

  it('knows the tag afterwards, so it cannot be received twice', async () => {
    const res = await send('receive', { items: [{ epc: A }], boxType: 'BT-R' });
    expect(res.status).toBe(409);
    expect(res.body.message).toContain('box-042');
  });

  it('refuses one name for two tags and creates nothing', async () => {
    const res = await send('receive', {
      items: [{ epc: 'E2000000000000000000B001', code: 'twin' }, { epc: 'E2000000000000000000B002', code: 'TWIN' }],
      boxType: 'BT-R',
    });
    expect(res.status).toBe(409);
    expect(res.body.error).toBe('duplicate_name');
    expect(await row('twin')).toBeUndefined();
  });
});

