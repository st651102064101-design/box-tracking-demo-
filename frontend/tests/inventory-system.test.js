import { readFileSync } from 'node:fs';
import vm from 'node:vm';
import { describe, it, expect } from 'vitest';

const sandbox = { window: {} };
vm.runInNewContext(readFileSync(new URL('../public/systems.js', import.meta.url), 'utf8'), sandbox);
const S = sandbox.window.Systems;

describe('Inventory system: stock and PDA, no gates', () => {
  it('is a valid choice and opens on the overview', () => {
    expect(S.valid('inventory')).toBe(true);
    expect(S.home('inventory')).toBe('overview');
  });

  it('offers stock, tracking, reports and setup, but no gate pages', () => {
    expect(['overview', 'inventory', 'track', 'reports', 'setup'].every((t) => S.allowsTab('inventory', t))).toBe(true);
    expect(S.allowsTab('inventory', 'gate')).toBe(false);
    expect(S.allowsTab('inventory', 'gatein')).toBe(false);
    expect(S.allowsTab('inventory', 'gateout')).toBe(false);
  });

  it('keeps the handheld on and drops the gate-only features', () => {
    expect(S.can('inventory', 'pda')).toBe(true);
    expect(S.can('inventory', 'plateReport')).toBe(false);
  });
});
