import { readFileSync } from 'node:fs';
import vm from 'node:vm';
import { describe, it, expect } from 'vitest';

const read = (p) => readFileSync(new URL(p, import.meta.url), 'utf8');
const sandbox = { window: {} };
vm.runInNewContext(read('../public/systems.js'), sandbox);
const S = sandbox.window.Systems;
const html = read('../public/legacy.html');

describe('receive is its own page, apart from returns', () => {
  it('is offered by Inventory and the full system', () => {
    expect([S.allowsTab('inventory', 'receive'), S.allowsTab('full', 'receive')]).toEqual([true, true]);
    expect(S.allowsTab('rfidgate', 'receive')).toBe(false);
  });

  it('has a menu button, a page, and posts to the receive endpoint', () => {
    expect(html).toContain('data-tab="receive"');
    expect(html).toContain('id="tab-receive"');
    expect(html).toContain("apiFetch('/api/gate/receive'");
  });

  it('needs the right to create boxes', () => {
    expect(html).toContain("receive:['box.create']");
    expect(html).toContain("receive:'box.create'");
  });

  it('turns a never-received box away from the return screen', () => {
    expect(html).toMatch(/b\.status==='pending'&&window\.Systems\.allowsTab\(currentSystem\(\),'receive'\)/);
  });

  it('can create a box type without leaving the page', () => {
    expect(html).toContain('id="btnRcvNewType"');
    expect(html).toContain("apiFetch('/api/masters/box-types'");
  });

  it('offers purchase orders on the receive page', () => {
    expect(html).toContain('id="rcvPO"');
    expect(html).toContain("apiFetch('/api/purchase-orders'");
    expect(html).toContain("apiFetch('/api/purchase-orders/'");
  });
});
