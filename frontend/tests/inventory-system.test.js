import { readFileSync } from 'node:fs';
import vm from 'node:vm';
import { describe, it, expect } from 'vitest';

const sandbox = { window: {} };
vm.runInNewContext(readFileSync(new URL('../public/systems.js', import.meta.url), 'utf8'), sandbox);
const S = sandbox.window.Systems;

describe('Inventory system', () => {
  it('is a valid choice and opens on the overview', () => {
    expect(S.valid('inventory')).toBe(true);
    expect(S.home('inventory')).toBe('overview');
  });

  it('offers inbound, outbound, stock, tracking, reports and setup', () => {
    expect(['overview', 'gatein', 'gateout', 'inventory', 'track', 'reports', 'setup'].every((t) => S.allowsTab('inventory', t))).toBe(true);
  });

  it('takes inbound by hand only, outbound by hand or Excel', () => {
    expect(S.mode('inventory', 'in', 'rfid')).toBe('manual');
    expect(S.mode('inventory', 'out', 'excel')).toBe('excel');
    expect(S.mode('inventory', 'out', 'rfid')).toBe('manual');
  });

  it('drops only the plate report', () => {
    expect(S.can('inventory', 'plateReport')).toBe(false);
    expect(S.can('inventory', 'manualReceive')).toBe(true);
  });
});
