/* Printable shelf labels. Pure text in, HTML out: no DOM. Each barcode is the
   location code itself, which is what the handheld looks up when scanned. */
(function () {
  function esc(s) {
    return String(s == null ? '' : s).replace(/[&<>"']/g, function (c) {
      return { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c];
    });
  }

  /* A4, two labels across, 95 x 50 mm each. */
  var CSS = '@page{size:A4;margin:8mm}'
    + 'body{margin:0;font-family:system-ui,sans-serif;background:#fff;color:#000}'
    + '.loc-sheet{display:flex;flex-wrap:wrap;gap:3mm;justify-content:center}'
    + '.loc-label{box-sizing:border-box;width:95mm;height:50mm;padding:3mm 5mm;border:0.3mm solid #000;'
    + 'text-align:center;overflow:hidden;break-inside:avoid;background:#fff;color:#000}'
    + '.loc-code{font:800 9mm/1.1 ui-monospace,Menlo,monospace}'
    + '.loc-sub{font-size:3.5mm;line-height:1.4;height:5mm;white-space:nowrap;overflow:hidden}'
    + '.loc-bar{margin-top:1mm;height:26mm}.loc-bar svg{height:26mm !important}';

  function labels(items) {
    return (items || []).filter(function (it) { return it && it.code; });
  }

  /** barcode(code) must return the SVG for that code. */
  function sheetHtml(items, barcode) {
    return '<div class="loc-sheet">' + labels(items).map(function (it) {
      return '<div class="loc-label"><div class="loc-code">' + esc(it.code) + '</div>'
        + '<div class="loc-sub">' + esc(it.sub) + '</div>'
        + '<div class="loc-bar">' + barcode(it.code) + '</div></div>';
    }).join('') + '</div>';
  }

  function documentHtml(items, barcode) {
    return '<!doctype html><html><head><meta charset="utf-8"><title>Shelf labels</title><style>'
      + CSS + '</style></head><body>' + sheetHtml(items, barcode) + '</body></html>';
  }

  window.LocLabels = { count: function (items) { return labels(items).length; }, documentHtml: documentHtml };
})();
