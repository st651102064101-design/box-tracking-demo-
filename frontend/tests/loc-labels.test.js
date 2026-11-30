import { readFileSync } from 'node:fs';
import vm from 'node:vm';
import { describe, it, expect } from 'vitest';

const read = (p) => readFileSync(new URL(p, import.meta.url), 'utf8');
const sandbox = { window: {} };
vm.runInNewContext(read('../public/loc-labels.js'), sandbox);
const L = sandbox.window.LocLabels;
const page = read('../public/legacy.html');

describe('shelf barcode labels', () => {
  it('prints one label per location, each encoding exactly its code', () => {
    const encoded = [];
    const doc = L.documentHtml(
      [{ code: 'A-R-01-1-01', sub: 'WH <1>' }, { code: 'A-R-01-1-02' }, { code: '' }],
      (code) => { encoded.push(code); return '<svg></svg>'; },
    );
    expect(encoded).toEqual(['A-R-01-1-01', 'A-R-01-1-02']);
    expect(doc.match(/class="loc-label"/g)).toHaveLength(2);
    expect(doc).toContain('WH &lt;1&gt;');
    expect(doc).toContain('@page');
  });

  it('is wired to the rack button and to each table row', () => {
    expect(page).toContain('/loc-labels.js');
    expect(page).toContain("printLocRack(pr.getAttribute('data-hier-print-wh')");
    expect(page).toContain('data-loc-print=');
  });

  it('can be viewed and printed from the rack map and the 3D view too', () => {
    expect(page).toContain('class="locmap-edit locmap-print"');
    expect(page).toMatch(/locBarcodeHtml\(code\)\+'<\/div>'/);
    expect(page).toContain('function(code){openLocLabelModal(code);}');
  });
});
