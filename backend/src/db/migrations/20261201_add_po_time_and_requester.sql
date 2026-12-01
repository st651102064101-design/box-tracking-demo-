ALTER TABLE purchase_orders
  ADD COLUMN IF NOT EXISTS po_time TEXT,
  ADD COLUMN IF NOT EXISTS requested_by TEXT NOT NULL DEFAULT '';

COMMENT ON COLUMN purchase_orders.po_time IS 'Time of day the PO was raised, HH:MM (local time of the office).';
COMMENT ON COLUMN purchase_orders.requested_by IS 'Employee name who asked for the purchase order.';
