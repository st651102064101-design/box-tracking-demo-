import { readFileSync } from 'node:fs';
import vm from 'node:vm';
import { describe, it, expect } from 'vitest';

const read = (p) => readFileSync(new URL(p, import.meta.url), 'utf8');
const sandbox = { window: {} };
vm.runInNewContext(read('../public/systems.js'), sandbox);
const S = sandbox.window.Systems;
const html = read('../public/legacy.html');

describe('the quick purchase order pop-up', () => {
  it('opens from the receive page and is not a menu of its own', () => {
    expect(html).toContain('id="irNewPo"');
    expect(html).toContain('function pqOpenModal(');
    expect(html).toContain('if(go)go.onclick=pqOpenModal;');
    expect(html).not.toContain('data-tab="po"');
    expect(html).not.toContain('id="tab-po"');
    expect(S.allowsTab('inventory', 'po')).toBe(false);
  });

  it('offers suppliers only, and shows who is ordering', () => {
    expect(html).toContain("(c.kind||'customer')==='supplier'");
    expect(html).toContain('id="pqBuyerShow"');
  });

  it('every receive starts with a new PO: no picking an old one, none without', () => {
    for (const gone of ['id="irNoPo"', 'id="irPoCards"', 'id="invPoSearch"', 'function irOpenPoById(']) {
      expect(html).not.toContain(gone);
    }
    expect(html).toContain("$('#irItemsCard').hidden=!irPo");
    expect(html).toContain('return irClosePo(poId)');
    expect(html).toContain('return irPoLoad(po.id);');
  });

  it('has an Excel mode whose column choices update the preview', () => {
    const modal = html.slice(html.indexOf('function pqOpenModal('), html.indexOf('function pqEnsureSupplier('));
    expect(modal).toContain("$('#poMapBox').addEventListener('change'");
    expect(modal).not.toContain('id="pqModeExcel"');
    expect(html).toContain('.pq-modal~.mfoot [hidden]{display:none !important}');
  });

  it('an import saves new suppliers and opens a single order for receiving', () => {
    const run = html.slice(html.indexOf('function poRunImport('), html.indexOf('function poCloseInline('));
    expect(run).toContain('pqEnsureSupplier(p.supplier)');
    expect(run).toContain('irPoLoad(created[0])');
  });

  it('open POs are shared: the Receive page lists every open PO from the server', () => {
    expect(html).toContain('id="irQueue"');
    expect(html).toContain('PO ที่ยังเปิดอยู่จากทุกเครื่อง');
    expect(html).toContain('function irLoadQueue(');
    expect(html).toContain("apiFetch('/api/purchase-orders?status=open'");
    expect(html).toContain("function irDequeue(id){irQueueInfo=irQueueInfo.filter(");
  });

  it('after creating a PO: receive now or later, remember for today, and a back button', () => {
    expect(html).toContain('function pqAfterCreate(');
    expect(html).toContain('id="pqRemember"');
    expect(html).toContain('id="pqAfterReceive"');
    expect(html).toContain('id="irBack"');
    expect(html).not.toContain('id="irCancelPo"');
    expect(html).not.toContain('>ยกเลิก PO<');
  });

  it('numbers the next PO after the highest one of that day', () => {
    const src = html.slice(html.indexOf('function pqNextId('), html.indexOf('function pqDefaults('));
    const ctx = {};
    vm.createContext(ctx);
    vm.runInContext(src, ctx);
    const used = [{ id: 'PO-20261201-001' }, { id: 'PO-20261201-007' }, { id: 'PO-20261130-050' }, { id: 'TEST-PO' }];
    expect(ctx.pqNextId(used, '2026-12-01')).toBe('PO-20261201-008');
    expect(ctx.pqNextId([], '2026-12-02')).toBe('PO-20261202-001');
  });
});
