import { readFileSync } from 'node:fs';
import vm from 'node:vm';
import { describe, it, expect } from 'vitest';

const sandbox = { window: {} };
vm.runInNewContext(readFileSync(new URL('../public/systems.js', import.meta.url), 'utf8'), sandbox);
const S = sandbox.window.Systems;

describe('Inventory system: stock, tracking, and inbound/outbound by hand or Excel', () => {
  it('is a valid choice and opens on the overview', () => {
    expect(S.valid('inventory')).toBe(true);
    expect(S.home('inventory')).toBe('overview');
  });

  it('offers stock, tracking, reports, setup and both gate pages', () => {
    expect(['overview', 'inventory', 'track', 'reports', 'setup', 'gatein', 'gateout'].every((t) => S.allowsTab('inventory', t))).toBe(true);
    expect(S.allowsTab('inventory', 'gate')).toBe(false);
  });

  it('receives and ships by hand or Excel only, never RFID', () => {
    expect(S.mode('inventory', 'in', 'rfid')).toBe('manual');
    expect(S.mode('inventory', 'out', 'rfid')).toBe('manual');
    expect(S.mode('inventory', 'out', 'excel')).toBe('excel');
  });

  it('keeps the handheld and drops only the plate report', () => {
    expect(S.can('inventory', 'pda')).toBe(true);
    expect(S.can('inventory', 'plateReport')).toBe(false);
  });
});
