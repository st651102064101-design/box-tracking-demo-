import { readFileSync } from 'node:fs';
import vm from 'node:vm';
import { describe, it, expect } from 'vitest';

const read = (p) => readFileSync(new URL(p, import.meta.url), 'utf8');
const sandbox = { window: {} };
vm.runInNewContext(read('../public/systems.js'), sandbox);
const S = sandbox.window.Systems;
const html = read('../public/legacy.html');

describe('the quick purchase order page', () => {
  it('is offered by Inventory only', () => {
    expect(S.allowsTab('inventory', 'po')).toBe(true);
    for (const id of ['full', 'rfidgate', 'gate1', 'gate2', 'gate3']) expect(S.allowsTab(id, 'po')).toBe(false);
  });

  it('has a menu button, a page and a way there from receiving', () => {
    expect(html).toContain('data-tab="po"');
    expect(html).toContain('id="tab-po"');
    expect(html).toContain('id="irNewPo"');
    expect(html).toContain("po:'master.manage'");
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
