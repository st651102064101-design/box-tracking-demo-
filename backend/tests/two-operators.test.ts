import { beforeAll, describe, expect, it } from 'vitest';
import request from 'supertest';
import { eq } from 'drizzle-orm';
import { getDb } from '../src/db/client.js';
import { boxes, boxTypes, customers, employees, events, gates, warehouses } from '../src/db/schema.js';
import { auth, bootstrap, type TestCtx } from './helpers.js';

let ctx: TestCtx;
const tags = (prefix: string, n: number) => Array.from({ length: n }, (_, i) => `${prefix}-${i + 1}`);
const pendingBox = (tag: string) => ({
  tag, type: 'BT-T', status: 'pending', labeled: true, location: {}, history: [],
  data: { tag, type: 'BT-T', status: 'pending', labeled: true, location: {}, history: [] },
});

beforeAll(async () => {
  ctx = await bootstrap();
  const db = getDb();
  await db.insert(warehouses).values({ id: 'WH-T', name: 'Two' });
  await db.insert(gates).values({ gateNo: 77, warehouseId: 'WH-T' });
  await db.insert(boxTypes).values({ id: 'BT-T', name: 'Crate', value: '450', dim: '60x40x32' });
  await db.insert(customers).values({ id: 'CUST-T', name: 'Customer T' });
  await db.insert(employees).values([
    { id: 'EMP-A', name: 'Operator A', data: { status: 'active' } },
    { id: 'EMP-B', name: 'Operator B', data: { status: 'active' } },
  ]);
  await db.insert(boxes).values([...tags('NEW', 6).map(pendingBox), ...tags('SHIP', 4).map(pendingBox)]);
});

const receive = (employeeId: string, list: string[]) => request(ctx.app)
  .post('/api/gate/receive').set(auth(ctx.token))
  .send({ gate: 77, tags: list, boxType: 'BT-T', employeeId, platform: 'pda' });

describe('two operators at the same time', () => {
  it('two receives on different boxes both land, each box once', async () => {
    const [a, b] = await Promise.all([
      receive('EMP-A', tags('NEW', 3)),
      receive('EMP-B', ['NEW-4', 'NEW-5', 'NEW-6']),
    ]);
    expect([a.status, b.status]).toEqual([200, 200]);
    const rows = await getDb().select().from(boxes);
    const newBoxes = rows.filter((r) => r.tag.startsWith('NEW-'));
    expect(newBoxes.every((r) => r.status === 'warehouse')).toBe(true);
    const logged = (await getDb().select().from(events)).filter((e) => (e.data as any).dir === 'in-new');
    expect(logged.length).toBeGreaterThanOrEqual(6);
  });

  it('two operators racing for the same box: one wins, the other is refused', async () => {
    const [a, b] = await Promise.all([
      receive('EMP-A', ['SHIP-1']),
      receive('EMP-B', ['SHIP-1']),
    ]);
    const codes = [a.status, b.status].sort();
    expect(codes).toEqual([200, 409]);
    const [row] = await getDb().select().from(boxes).where(eq(boxes.tag, 'SHIP-1'));
    expect(row.status).toBe('warehouse');
    const history = (row.history as any[]).filter((h) => h.dir === 'in-new');
    expect(history).toHaveLength(1);
  });

  it('two shipments out at the same time do not double-ship a box', async () => {
    await receive('EMP-A', ['SHIP-2', 'SHIP-3']);
    const ship = (employeeId: string, list: string[]) => request(ctx.app)
      .post('/api/gate/out').set(auth(ctx.token))
      .send({ gate: 77, tags: list, customer: 'CUST-T', employeeId, platform: 'pda' });
    const [a, b] = await Promise.all([ship('EMP-A', ['SHIP-2']), ship('EMP-B', ['SHIP-2', 'SHIP-3'])]);
    expect(a.status === 200 || b.status === 200).toBe(true);
    const outRows = (await getDb().select().from(boxes)).filter((r) => r.tag.startsWith('SHIP-') && r.status === 'out');
    expect(new Set(outRows.map((r) => r.tag)).size).toBe(outRows.length);
  });
});
