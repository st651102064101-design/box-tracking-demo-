import { beforeAll, describe, expect, it } from 'vitest';
import request from 'supertest';
import { bootstrap, auth, type TestCtx } from './helpers.js';

let ctx: TestCtx;
beforeAll(async () => { ctx = await bootstrap(); });

describe('which hardware this site uses', () => {
  it('starts with everything in use', async () => {
    const res = await request(ctx.app).get('/api/system/devices').set(auth(ctx.token));
    expect(res.status).toBe(200);
    expect(res.body).toEqual({ fx9600: true, lpr: true, pdaBarcode: true, pdaRfid: true });
  });

  it('saves a set chosen by the super admin and reads it back', async () => {
    const put = await request(ctx.app).put('/api/system/devices').set(auth(ctx.token))
      .send({ fx9600: false, lpr: false, pdaBarcode: true, pdaRfid: false });
    expect(put.status).toBe(200);
    const get = await request(ctx.app).get('/api/system/devices').set(auth(ctx.token));
    expect(get.body).toMatchObject({ fx9600: false, lpr: false, pdaBarcode: true, pdaRfid: false });
  });

  it('rejects a value that is not true or false', async () => {
    const res = await request(ctx.app).put('/api/system/devices').set(auth(ctx.token))
      .send({ fx9600: 'no', lpr: true, pdaBarcode: true, pdaRfid: true });
    expect(res.status).toBe(400);
  });
});
