import { readFileSync } from 'node:fs';
import vm from 'node:vm';
import { describe, it, expect } from 'vitest';

const read = (p) => readFileSync(new URL(p, import.meta.url), 'utf8');
const html = read('../public/legacy.html');

// The PO importer is plain page script, so it is run here against the same
// SheetJS build the page ships with.
const bundle = html.match(/<script>\/\*! xlsx\.js[\s\S]*?<\/script>/)[0]
  .replace(/^<script>/, '').replace(/<\/script>$/, '');
const fns = html.slice(html.indexOf('var PO_HEAD='), html.indexOf('function poShowPreview('));

function loadPoParser() {
  const ctx = { window: {}, S: { boxtypes: { 'BT-001': { id: 'BT-001', name: 'ลังพลาสติก 60L' } } } };
  vm.createContext(ctx);
  vm.runInContext(bundle + '\n;var XLSX_OK = typeof XLSX !== "undefined";', ctx);
  vm.runInContext(fns, ctx);
  return ctx;
}

function workbook(ctx, aoa) {
  const ws = ctx.XLSX.utils.aoa_to_sheet(aoa);
  const wb = ctx.XLSX.utils.book_new();
  ctx.XLSX.utils.book_append_sheet(wb, ws, 'PO');
  return ctx.XLSX.read(ctx.XLSX.write(wb, { type: 'array', bookType: 'xlsx' }), { type: 'array', cellDates: true });
}

describe('purchase orders from Excel', () => {
  it('the page has the template, the file picker, the new type row and the import button', () => {
    for (const id of ['poNtAdd', 'poNtName', 'poImportFile', 'poImportGo', 'poPick', 'poMapBox']) {
      expect(html).toContain(`id="${id}"`);
    }
    expect(html).toContain("apiFetch('/api/purchase-orders',{method:'POST'");
  });

  it('reads several POs from one sheet, grouping lines by PO number', () => {
    const ctx = loadPoParser();
    expect(ctx.XLSX_OK).toBe(true);
    const wb = workbook(ctx, [
      ['เลขที่ PO', 'วันที่', 'ผู้ขาย', 'ประเภทกล่อง', 'จำนวน'],
      ['PO-1', '2026-12-01', 'ABC', 'ลังพลาสติก 60L', 10],
      ['PO-1', '2026-12-01', 'ABC', 'BT-001', 5],
      ['PO-2', '03/12/2026', 'XYZ', 'ลังพลาสติก 60L', 3],
    ]);
    const res = ctx.poParseWorkbook(wb);
    expect(res.errors).toEqual([]);
    expect(res.pos).toEqual([
      { id: 'PO-1', poDate: '2026-12-01', supplier: 'ABC', lines: [{ boxType: 'BT-001', qty: 15 }] },
      { id: 'PO-2', poDate: '2026-12-03', supplier: 'XYZ', lines: [{ boxType: 'BT-001', qty: 3 }] },
    ]);
  });

  it('names the row when a box type is unknown or a quantity is not a whole number', () => {
    const ctx = loadPoParser();
    const wb = workbook(ctx, [
      ['เลขที่ PO', 'ประเภทกล่อง', 'จำนวน'],
      ['PO-9', 'ไม่มีในระบบ', 2],
      ['PO-9', 'ลังพลาสติก 60L', 1.5],
      ['', 'ลังพลาสติก 60L', 1],
    ]);
    const res = ctx.poParseWorkbook(wb);
    expect(res.errors).toEqual([
      'แถว 2: ไม่รู้จักประเภท "ไม่มีในระบบ" (เพิ่มประเภทใหม่ในฟอร์มก่อน)',
      'แถว 3: จำนวนต้องเป็นจำนวนเต็มบวก',
      'แถว 4: ไม่มีเลขที่ PO',
    ]);
  });

  it('refuses a file without the PO or quantity columns', () => {
    const ctx = loadPoParser();
    expect(ctx.poParseWorkbook(workbook(ctx, [['a', 'b'], [1, 2]])).error).toContain('เลขที่ PO');
    expect(ctx.poParseWorkbook(workbook(ctx, [['เลขที่ PO', 'x'], ['PO-1', 'y']])).error).toContain('ประเภทกล่อง');
  });

  it('a PO line takes a typed box-type name, not a fixed list', () => {
    expect(html).toContain('list="poTypeList"');
    expect(html).not.toContain('<select class="po-type"');
    expect(html).toContain('function poResolveTypes(');
  });

  it('the PO form asks for the time and who requested it', () => {
    expect(html).toContain('id="poTime"');
    expect(html).toContain('id="poRequester"');
    expect(html).toContain('requestedBy:val(');
  });

  it('picking a PO fills the supplier and the box type from it', () => {
    expect(html).toContain('function poPicked(');
    expect(html).toContain("addEventListener('change',poPicked)");
    expect(html).toContain('data-po-type=');
  });

  it('a picked PO sets the supplier and hides the fields it already gives', () => {
    expect(html).toContain('id="rcvSupplierField"');
    expect(html).toContain('id="rcvTypeField"');
    expect(html).toContain("supF.hidden=true");
  });

  it('has no template download, and maps the columns of the file chosen', () => {
    expect(html).not.toContain('poTemplate');
    expect(html).not.toContain('poDownloadTemplate');
    expect(html).toContain('accept=".xlsx,.xls,.csv"');
    expect(html).toContain('var PO_FILE_RE=/\\.(xlsx|xls|csv)$/i');
  });

  it('builds the POs from a mapping chosen by hand, not from fixed headers', () => {
    const ctx = loadPoParser();
    const wb = workbook(ctx, [
      ['หมายเหตุ', 'รหัสสั่ง', 'ของ', 'จำนวนชิ้น'],
      ['x', 'PO-7', 'ลังพลาสติก 60L', 4],
    ]);
    const rows = ctx.XLSX.utils.sheet_to_json(wb.Sheets[wb.SheetNames[0]], { header: 1, defval: '', raw: true, blankrows: false });
    const map = { id: 1, type: 2, qty: 3, date: -1, supplier: -1 };
    const res = ctx.poBuildFromRows(rows, 0, map);
    expect(res.errors).toEqual([]);
    expect(res.pos).toEqual([{ id: 'PO-7', poDate: '', supplier: '', lines: [{ boxType: 'BT-001', qty: 4 }] }]);
  });

  it('in Inventory a PO line is an item name, and a new name is created with its type', () => {
    expect(html).toContain('function poInvMode(');
    expect(html).toContain('function poResolveItems(');
    expect(html).toContain("apiFetch('/api/items',{method:'POST'");
    expect(html).toContain('class="po-cat"');
  });

  it('the receive page sends the item for new boxes in Inventory, and keeps the other systems as they were', () => {
    expect(html).toContain('id="rcvItemField"');
    expect(html).toContain('function rcvPutItems(');
    expect(html).toContain("'/api/items/boxes/'");
    expect(html).toContain("var newTags=rcvCodes.filter(");
  });

  it('the box table shows the products in each box, in Inventory only', () => {
    expect(html).toContain('function invBoxColumn(');
    expect(html).toContain("apiFetch('/api/items/boxes',");
    expect(html).toContain("th.textContent='สินค้าในกล่อง'");
    expect(html).toContain('emptyRow(poInvMode()?9:8,');
  });

  it('master data has the item list and custom fields, hidden outside Inventory', () => {
    expect(html).toContain('id="stabItem" style="display:none;"');
    expect(html).toContain('id="ssec-item"');
    expect(html).toContain('function invItemsRender(');
    expect(html).toContain("apiFetch('/api/items/fields',{method:'PUT'");
    expect(html).toContain("tab.style.display=poInvMode()?'':'none';");
    expect(html).toContain("tab.textContent='สินค้า'");
  });

  it('Inventory receive page: PO items with progress, boxes per item, draft kept in the browser', () => {
    expect(html).toContain('id="invRecv" class="inv-recv" hidden');
    expect(html).toContain("'/api/items/po/'+encodeURIComponent(id)+'/progress'");
    expect(html).toContain('function irConfirm(');
    expect(html).toContain('localStorage.setItem(IR_DRAFT');
    expect(html).toContain('function irAsk(');
    expect(html).toContain('function irUndo(');
    expect(html).toContain("'/api/items/box-codes'");
    expect(html).toContain('function irPrintLabels(');
  });
});
