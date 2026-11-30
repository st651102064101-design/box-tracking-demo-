/// The installation-wide system the web picked (GET /api/system/active).
///
/// The handheld follows whatever the web shows, so one choice on the web is
/// what every PDA does. Inventory is the one system with no gates: no Gate
/// In/Out tiles on home and no gate change in the sheet. Everything else
/// (stock, tracking, cycle count, radar, tag read/write) stays.
const inventorySystemId = 'inventory';

/// Whether this system offers the gate screens (Gate In/Out, gate change).
bool systemHasGates(String systemId) => systemId != inventorySystemId;
