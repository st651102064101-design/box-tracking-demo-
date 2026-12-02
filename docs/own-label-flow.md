# Receiving boxes that arrive without a barcode (Inventory)

```mermaid
flowchart LR
  A[Open the PO] --> B[Count boxes per item +/-]
  B --> C[Tap: ยืนยันรับ]
  C --> D[Server gives codes BX-000123...]
  D --> E[Boxes received against the PO]
  E --> F[Label sheet opens]
  F --> G[Tap: พิมพ์ป้าย, stick on boxes]
```
Three taps after the PO is open. Codes come from a counter that only moves
forward, so two receivers never get the same code. Boxes that already carry a
barcode are scanned as before and keep their own code.
