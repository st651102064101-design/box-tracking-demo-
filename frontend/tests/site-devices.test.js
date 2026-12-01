import { readFileSync } from 'node:fs';
import { describe, it, expect } from 'vitest';

const page = readFileSync(new URL('../public/legacy.html', import.meta.url), 'utf8');

describe('site hardware choice is wired into the page', () => {
  it('loads at boot and filters the features and PDA tiles', () => {
    expect(page).toContain("return loadSiteDevices();");
    expect(page).toContain("root.classList.toggle('no-'+f,!featureOn(id,f));");
    expect(page).toContain("pdaShown=pdaDeviceRegistry.filter(");
    expect(page).toContain("featureOn(sys,'rfid')");
  });

  it('offers the four choices to the super admin only (server enforces it)', () => {
    expect(page).toContain("data-site-kind=\"'+k[0]+'\"");
    expect(page).toContain("html.no-rfid .hw-none,html.no-rfid .hw-more");
  });
});
