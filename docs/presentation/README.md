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

## Mock cycle สำหรับถ่ายเอง (แนะนำ)

สลับสถานะ **3 กล่อง** ทุก 5 วินาที ให้อยู่หน้าคลังกล่องแล้วกดอัดเอง:

```bash
# API + frontend ต้องรันอยู่แล้ว
node scripts/demo-cycle-3boxes.mjs
```

| จังหวะ | สถานะ | ตำแหน่ง |
|---|---|---|
| ส่งออก | **ออกไปแล้ว** | ลูกค้า บจก. เอเชีย ฟู้ดส์ |
| รับเข้า | **พร้อมส่งออก** (พร้อมใช้งาน) | **จุดพัก** · STG-01 |

กล่องที่ใช้: `CRT-01`, `TOTE-01`, `CRT-02` (ลัง/โทเทอ — ไม่ใช้พาเลท)  
บน UI: **คลังกล่อง → รายใบ → ทั้งหมด** แล้วใส่ search chips สามรหัสนี้  
วันส่ง / วันรับ คนละวัน · คอลัมน์ **วันที่ต้องคืน** โชว์ตอนสถานะส่งออก

**หน้าภาพรวม** ก็สลับตัวเลขคู่กันทุกรอบ:
- สถานะ: **พร้อมส่งออก** ↔ **อยู่กับลูกค้า**
- ความเคลื่อนไหว: **ขาเข้า** ↔ **ขาออก**

ช่วงห่างปรับได้: `INTERVAL=5000 node scripts/demo-cycle-3boxes.mjs`

## GIF: Zebra Robot ผ่าน RFID Gate

หุ่น Zebra ยกพาเลท + กล่อง 3 ใบ ขับผ่านเสาคู่ FX9600:

| ไฟล์ | เนื้อหา |
|---|---|
| `demo-zebra-robot-rfid-inbound.gif` / `.mp4` | ยกพาเลท → ขับเข้า Dual Antenna Gate → scan rings |
| `demo-zebra-robot-rfid-outbound.gif` / `.mp4` | ยกพาเลท → ขับออก Dual Antenna Gate → ออกนอกคลัง |

สร้างใหม่:
```bash
node scripts/record-zebra-robot-rfid-gif.mjs       # inbound
node scripts/record-zebra-robot-rfid-gif.mjs out   # outbound
```

## วิดีโอตัวอย่างใน repo (ถ้าต้องการใช้สำเร็จรูป)

| ไฟล์ | เนื้อหา |
|---|---|
| `demo-outbound-inventory-realtime.mp4` / `.gif` | 5 กล่อง พร้อมส่งออก → ออกไปแล้ว |
| `demo-inbound-inventory-realtime.mp4` / `.gif` | 5 กล่อง ออกไปแล้ว → พร้อมส่งออก |

คลิปสำรอง (นำทางหน้าอื่น) ยังอยู่ใน `media/demo-*.mp4`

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
