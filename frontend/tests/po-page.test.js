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
    expect(html).toContain('filter(isSupplierKind).map(function(c){return c.name;})');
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
