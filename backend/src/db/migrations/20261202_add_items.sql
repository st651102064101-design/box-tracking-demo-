-- Inventory system: items (รายการสินค้า) that boxes hold. A box stays the
-- thing that carries a barcode or RFID tag; the items inside it are stored
-- here. Only the Inventory system uses these tables.

CREATE TABLE IF NOT EXISTS items (
  id          TEXT PRIMARY KEY,
  name        TEXT NOT NULL,
  category    TEXT NOT NULL DEFAULT '',
  unit        TEXT NOT NULL DEFAULT '',
  code        TEXT,
  extra       JSONB NOT NULL DEFAULT '{}'::jsonb,
  active      BOOLEAN NOT NULL DEFAULT TRUE,
  created_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at  TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- Custom fields each customer defines for items (expiry date, lot, supplier…).
CREATE TABLE IF NOT EXISTS item_fields (
  key         TEXT PRIMARY KEY,
  label       TEXT NOT NULL,
  kind        TEXT NOT NULL DEFAULT 'text',
  sort_order  INTEGER NOT NULL DEFAULT 0,
  created_at  TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- Which item a box holds, and how many of it.
CREATE TABLE IF NOT EXISTS box_items (
  id          SERIAL PRIMARY KEY,
  box_tag     TEXT NOT NULL,
  item_id     TEXT NOT NULL REFERENCES items(id),
  qty         INTEGER NOT NULL DEFAULT 0 CHECK (qty >= 0),
  updated_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
  UNIQUE (box_tag, item_id)
);
