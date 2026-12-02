-- PO delivery documents and supplier barcode/package mappings for Inventory receiving.
ALTER TABLE purchase_orders ADD COLUMN IF NOT EXISTS delivery_photo TEXT;

CREATE TABLE IF NOT EXISTS item_barcodes (
  barcode        TEXT PRIMARY KEY,
  item_id        TEXT NOT NULL REFERENCES items(id) ON DELETE CASCADE,
  units_per_pack INTEGER NOT NULL DEFAULT 1 CHECK (units_per_pack > 0),
  created_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at     TIMESTAMPTZ NOT NULL DEFAULT now()
);
