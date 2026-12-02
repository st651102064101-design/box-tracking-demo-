-- Items created from a purchase order or a scan start as drafts (only a name);
-- the details are completed later and the item becomes active.
ALTER TABLE items ADD COLUMN IF NOT EXISTS status TEXT NOT NULL DEFAULT 'active';
