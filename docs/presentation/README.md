# Box Tracking Demo — Customer Presentation

ไฟล์ PowerPoint 16:9 สำหรับนำเสนอลูกค้า (Corporate Technology Demo)

## ไฟล์

- `Box-Tracking-Demo-Presentation.pptx` — เปิดด้วย PowerPoint / Google Slides / Canva (Import)
- `assets/` — ภาพพื้นหลัง 3D style ของแต่ละสไลด์
- `build_pptx.py` — สคริปต์สร้าง PPTX ใหม่เมื่อแก้ layout

## โครงสร้าง 5 สไลด์

| # | หัวข้อ | เนื้อหา |
|---|---|---|
| 01 | Cover | Box Tracking Demo + ฉากคลัง / Zebra RFID Gate / Forklift |
| 02 | Master Data | เพิ่มข้อมูลกล่อง · Box ID · ผูก RFID Tag · บันทึก |
| 03 | Outbound | Animation sequence ส่งออก + **ช่องว่าง** วาง screenshot/video รายงาน |
| 04 | Inbound | Animation sequence รับเข้า + **ช่องว่าง** วาง screenshot/video รายงาน |
| 05 | Reports | Dashboard overview + **ช่องว่าง** วาง screenshot/video ระบบจริง |

## วิดีโอหลักสำหรับ Presentation (2 คลิป)

ถ่ายที่หน้า **คลังกล่อง** ให้เห็นสถานะอัปเดต realtime เมื่อมีรับเข้า/จ่ายออก:

| ไฟล์ | เนื้อหา |
|---|---|
| `demo-inbound-inventory-realtime.mp4` / `.gif` | อยู่หน้าคลังกล่อง → รับเข้า → แถว/สถานะกล่องอัปเดตเอง |
| `demo-outbound-inventory-realtime.mp4` / `.gif` | อยู่หน้าคลังกล่อง → จ่ายออก → สถานะเปลี่ยนเป็นส่งลูกค้า |

คลิปสำรอง (นำทางหน้าอื่น) ยังอยู่ใน `media/demo-*.mp4` ถ้าต้องการใช้ประกอบ

## วิธีใส่ภาพ/วิดีโอระบบจริงในสไลด์

1. เปิด `.pptx` ใน PowerPoint หรือ Canva
2. สไลด์ 03–05 มีกรอบข้อความ `… WEB REPORT` / `BOX TRACKING DASHBOARD`
3. ลบข้อความ placeholder แล้วแทรกวิดีโอจาก `media/` ด้านบน (หรือ screenshot ของคุณเอง)

## สร้างไฟล์ใหม่

```bash
cd docs/presentation
python3 build_pptx.py
```

## ธีม

Dark Navy + Electric Blue · ไม่ใส่ข้อมูล Dashboard ปลอม
