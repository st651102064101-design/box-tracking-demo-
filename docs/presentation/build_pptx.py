#!/usr/bin/env python3
"""Build Box Tracking Demo customer presentation (16:9 PowerPoint)."""

from __future__ import annotations

from pathlib import Path

from pptx import Presentation
from pptx.dml.color import RGBColor
from pptx.enum.shapes import MSO_SHAPE
from pptx.enum.text import PP_ALIGN, MSO_ANCHOR
from pptx.oxml.ns import qn
from pptx.oxml import parse_xml
from pptx.util import Emu, Inches, Pt

ROOT = Path(__file__).resolve().parent
ASSETS = ROOT / "assets"
OUT = ROOT / "Box-Tracking-Demo-Presentation.pptx"

# 16:9 widescreen
SLIDE_W = Inches(13.333)
SLIDE_H = Inches(7.5)

NAVY = RGBColor(0x07, 0x12, 0x24)
NAVY_SOFT = RGBColor(0x0E, 0x1F, 0x3A)
ELECTRIC = RGBColor(0x00, 0xB4, 0xFF)
ELECTRIC_DIM = RGBColor(0x3D, 0x9E, 0xFF)
WHITE = RGBColor(0xF5, 0xF8, 0xFF)
MUTED = RGBColor(0xA8, 0xB8, 0xD0)
ACCENT_LINE = RGBColor(0x00, 0xD4, 0xFF)
PLACEHOLDER_BG = RGBColor(0x0A, 0x18, 0x2E)
PLACEHOLDER_BORDER = RGBColor(0x2A, 0x6F, 0xA8)


def set_run(run, *, size=18, bold=False, color=WHITE, font="Calibri"):
    """Set Latin + Thai-capable east-Asian font so Thai text renders on all platforms."""
    run.font.name = font
    run.font.size = Pt(size)
    run.font.bold = bold
    run.font.color.rgb = color
    # OOXML: also pin ea/cs fonts (Calibri alone often drops Thai glyphs in preview tools)
    rPr = run._r.get_or_add_rPr()
    for tag in ("a:latin", "a:ea", "a:cs"):
        node = rPr.find(qn(tag))
        if node is not None:
            rPr.remove(node)
    rPr.append(parse_xml(f'<a:latin xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" typeface="{font}"/>'))
    rPr.append(parse_xml('<a:ea xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" typeface="Noto Sans Thai"/>'))
    rPr.append(parse_xml('<a:cs xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" typeface="Noto Sans Thai"/>'))


def add_textbox(slide, left, top, width, height, text, *, size=18, bold=False, color=WHITE, align=PP_ALIGN.LEFT, font="Calibri", anchor=MSO_ANCHOR.TOP):
    box = slide.shapes.add_textbox(left, top, width, height)
    tf = box.text_frame
    tf.word_wrap = True
    tf.auto_size = None
    try:
        tf._txBody.bodyPr.set(qn("a:anchor"), "t" if anchor == MSO_ANCHOR.TOP else "ctr")
    except Exception:
        pass
    p = tf.paragraphs[0]
    p.alignment = align
    run = p.add_run()
    run.text = text
    set_run(run, size=size, bold=bold, color=color, font=font)
    return box


def add_multiline(slide, left, top, width, height, lines, *, align=PP_ALIGN.LEFT):
    """lines: list of (text, size, bold, color)"""
    box = slide.shapes.add_textbox(left, top, width, height)
    tf = box.text_frame
    tf.word_wrap = True
    for i, (text, size, bold, color) in enumerate(lines):
        p = tf.paragraphs[0] if i == 0 else tf.add_paragraph()
        p.alignment = align
        p.space_after = Pt(6)
        run = p.add_run()
        run.text = text
        set_run(run, size=size, bold=bold, color=color)
    return box


def add_rect(slide, left, top, width, height, fill, *, line=None, line_w=Pt(1.5)):
    shape = slide.shapes.add_shape(MSO_SHAPE.ROUNDED_RECTANGLE, left, top, width, height)
    shape.fill.solid()
    shape.fill.fore_color.rgb = fill
    if line is None:
        shape.line.fill.background()
    else:
        shape.line.color.rgb = line
        shape.line.width = line_w
    # softer corners
    try:
        shape.adjustments[0] = 0.08
    except Exception:
        pass
    return shape


def add_pill(slide, left, top, width, height, text, *, fill=ELECTRIC, text_color=NAVY):
    shape = add_rect(slide, left, top, width, height, fill, line=None)
    tf = shape.text_frame
    tf.word_wrap = False
    p = tf.paragraphs[0]
    p.alignment = PP_ALIGN.CENTER
    run = p.add_run()
    run.text = text
    set_run(run, size=11, bold=True, color=text_color)
    try:
        tf._txBody.bodyPr.set(qn("a:anchor"), "ctr")
    except Exception:
        pass
    return shape


def add_full_bg_image(slide, path: Path):
    pic = slide.shapes.add_picture(str(path), 0, 0, width=SLIDE_W, height=SLIDE_H)
    # send to back
    spTree = slide.shapes._spTree
    sp = pic._element
    spTree.remove(sp)
    spTree.insert(2, sp)
    return pic


def add_dim_overlay(slide, alpha_hint=True):
    """Semi-opaque navy veil so text stays readable over photo."""
    overlay = slide.shapes.add_shape(MSO_SHAPE.RECTANGLE, 0, 0, SLIDE_W, SLIDE_H)
    overlay.fill.solid()
    overlay.fill.fore_color.rgb = NAVY
    overlay.line.fill.background()
    # Approx 45% opacity via solidFill srgbClr with alpha
    solid = overlay.fill._xPr.solidFill
    srgb = solid.find(qn("a:srgbClr"))
    if srgb is None:
        # python-pptx already set srgbClr
        pass
    else:
        for child in list(srgb):
            srgb.remove(child)
        alpha = parse_xml(
            f'<a:alpha xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" val="42000"/>'
        )
        srgb.append(alpha)
    return overlay


def add_media_placeholder(slide, left, top, width, height, title, subtitle):
    """Dashed-style empty frame for real screenshot / video."""
    outer = add_rect(slide, left, top, width, height, PLACEHOLDER_BG, line=PLACEHOLDER_BORDER, line_w=Pt(2))
    # Inner dashed look via second thinner rect
    inset = Inches(0.12)
    inner = slide.shapes.add_shape(
        MSO_SHAPE.ROUNDED_RECTANGLE,
        left + inset,
        top + inset,
        width - 2 * inset,
        height - 2 * inset,
    )
    inner.fill.background()
    inner.line.color.rgb = ELECTRIC_DIM
    inner.line.width = Pt(1.25)
    try:
        inner.adjustments[0] = 0.06
    except Exception:
        pass

    add_textbox(
        slide,
        left + Inches(0.25),
        top + height / 2 - Inches(0.55),
        width - Inches(0.5),
        Inches(0.4),
        title,
        size=16,
        bold=True,
        color=ELECTRIC,
        align=PP_ALIGN.CENTER,
    )
    add_textbox(
        slide,
        left + Inches(0.25),
        top + height / 2 - Inches(0.1),
        width - Inches(0.5),
        Inches(0.7),
        subtitle,
        size=12,
        bold=False,
        color=MUTED,
        align=PP_ALIGN.CENTER,
    )
    return outer


def add_step_card(slide, left, top, width, height, num, title, desc):
    card = add_rect(slide, left, top, width, height, NAVY_SOFT, line=ELECTRIC_DIM, line_w=Pt(1))
    # number badge
    badge = slide.shapes.add_shape(MSO_SHAPE.OVAL, left + Inches(0.18), top + Inches(0.22), Inches(0.42), Inches(0.42))
    badge.fill.solid()
    badge.fill.fore_color.rgb = ELECTRIC
    badge.line.fill.background()
    tf = badge.text_frame
    p = tf.paragraphs[0]
    p.alignment = PP_ALIGN.CENTER
    run = p.add_run()
    run.text = str(num)
    set_run(run, size=14, bold=True, color=NAVY)
    try:
        tf._txBody.bodyPr.set(qn("a:anchor"), "ctr")
    except Exception:
        pass

    add_textbox(slide, left + Inches(0.72), top + Inches(0.2), width - Inches(0.9), Inches(0.35), title, size=14, bold=True, color=WHITE)
    add_textbox(slide, left + Inches(0.72), top + Inches(0.55), width - Inches(0.9), Inches(0.55), desc, size=11, bold=False, color=MUTED)
    return card


def add_footer(slide, page, total=5):
    add_textbox(
        slide,
        Inches(0.5),
        Inches(7.05),
        Inches(8),
        Inches(0.3),
        "BOX TRACKING DEMO  ·  RFID AUTOMATED INBOUND & OUTBOUND",
        size=9,
        color=MUTED,
    )
    add_textbox(
        slide,
        Inches(11.2),
        Inches(7.05),
        Inches(1.6),
        Inches(0.3),
        f"{page:02d} / {total:02d}",
        size=10,
        bold=True,
        color=ELECTRIC,
        align=PP_ALIGN.RIGHT,
    )


def build():
    prs = Presentation()
    prs.slide_width = SLIDE_W
    prs.slide_height = SLIDE_H
    blank = prs.slide_layouts[6]

    # ─── SLIDE 1: Cover ───────────────────────────────────────────────
    s1 = prs.slides.add_slide(blank)
    add_full_bg_image(s1, ASSETS / "slide01-cover.jpg")
    add_dim_overlay(s1)
    add_pill(s1, Inches(0.7), Inches(1.55), Inches(3.4), Inches(0.38), "PRESENTATION CONCEPT")
    add_multiline(
        s1,
        Inches(0.7),
        Inches(2.2),
        Inches(11.5),
        Inches(2.2),
        [
            ("BOX TRACKING DEMO", 44, True, WHITE),
            ("RFID Automated Inbound & Outbound Tracking System", 20, False, ELECTRIC),
            ("ติดตามกล่องอัตโนมัติผ่าน Zebra RFID Gate · ตั้งแต่ Master Data ถึงรายงานบน Web", 14, False, MUTED),
        ],
    )
    add_textbox(
        s1,
        Inches(0.7),
        Inches(5.5),
        Inches(10),
        Inches(0.5),
        "Zebra Industrial RFID  ·  Forklift & Pallet Flow  ·  Web Application Visibility",
        size=13,
        color=MUTED,
    )
    add_footer(s1, 1)

    # ─── SLIDE 2: Master Data ─────────────────────────────────────────
    s2 = prs.slides.add_slide(blank)
    add_full_bg_image(s2, ASSETS / "slide02-master-data.jpg")
    add_dim_overlay(s2)
    add_pill(s2, Inches(0.55), Inches(0.35), Inches(2.2), Inches(0.34), "DATA SETUP")
    add_multiline(
        s2,
        Inches(0.55),
        Inches(0.8),
        Inches(8),
        Inches(1.2),
        [
            ("Master Data Management", 32, True, WHITE),
            ("เพิ่มข้อมูลกล่อง · กำหนด Box ID · ผูก RFID Tag · บันทึกลงระบบ", 14, False, MUTED),
        ],
    )

    steps = [
        ("เพิ่ม Master Data", "สร้างข้อมูลกล่องและสินค้าในระบบ"),
        ("กำหนด Box ID", "ระบุรหัสกล่องที่ใช้ติดตามทั้งวงจร"),
        ("ผูก RFID Tag", "เชื่อม EPC / Tag กับกล่องจริง"),
        ("บันทึกเข้าสู่ระบบ", "พร้อมใช้งานที่ประตู RFID Gate"),
    ]
    card_w = Inches(2.9)
    gap = Inches(0.22)
    start_x = Inches(0.55)
    y = Inches(5.35)
    for i, (title, desc) in enumerate(steps):
        x = start_x + i * (card_w + gap)
        add_step_card(s2, x, y, card_w, Inches(1.35), i + 1, title, desc)
    add_footer(s2, 2)

    # ─── SLIDE 3: Outbound ────────────────────────────────────────────
    s3 = prs.slides.add_slide(blank)
    add_full_bg_image(s3, ASSETS / "slide03-outbound.jpg")
    add_dim_overlay(s3)
    add_pill(s3, Inches(0.55), Inches(0.3), Inches(2.0), Inches(0.34), "OUTBOUND")
    add_multiline(
        s3,
        Inches(0.55),
        Inches(0.7),
        Inches(7.2),
        Inches(1.0),
        [
            ("ส่งออกผ่าน Zebra RFID Gate", 28, True, WHITE),
            ("Forklift ยกพาเลท · กล่องผ่าน Gate · ระบบอัปเดตสถานะ Outbound", 13, False, MUTED),
        ],
    )

    flow = [
        "1  Forklift เข้าหา RFID Gate",
        "2  ยกพาเลทกล่องที่มี RFID Tag",
        "3  ผ่าน Zebra Gate — อ่านหลายแท็กพร้อมกัน",
        "4  ส่งสัญญาณเข้า Web Application",
        "5  แสดงสถานะ Outbound และรายการกล่อง",
    ]
    # left flow panel
    panel = add_rect(s3, Inches(0.55), Inches(2.0), Inches(5.6), Inches(4.5), NAVY_SOFT, line=ELECTRIC_DIM, line_w=Pt(1))
    add_textbox(s3, Inches(0.8), Inches(2.2), Inches(5.1), Inches(0.35), "ANIMATION SEQUENCE", size=12, bold=True, color=ELECTRIC)
    for i, line in enumerate(flow):
        add_textbox(
            s3,
            Inches(0.85),
            Inches(2.7) + Inches(i * 0.55),
            Inches(5.0),
            Inches(0.45),
            line,
            size=14,
            color=WHITE,
        )

    add_media_placeholder(
        s3,
        Inches(6.5),
        Inches(2.0),
        Inches(6.3),
        Inches(4.5),
        "OUTBOUND WEB REPORT",
        "วาง Screenshot / Video จากหน้าเว็บ Box Tracking\n(หน้ารายงานตอนส่งออก)",
    )
    add_footer(s3, 3)

    # ─── SLIDE 4: Inbound ─────────────────────────────────────────────
    s4 = prs.slides.add_slide(blank)
    add_full_bg_image(s4, ASSETS / "slide04-inbound.jpg")
    add_dim_overlay(s4)
    add_pill(s4, Inches(0.55), Inches(0.3), Inches(1.9), Inches(0.34), "INBOUND")
    add_multiline(
        s4,
        Inches(0.55),
        Inches(0.7),
        Inches(7.2),
        Inches(1.0),
        [
            ("รับเข้าผ่าน Zebra RFID Gate", 28, True, WHITE),
            ("พาเลทเข้าคลัง · RFID อ่านแท็ก · ระบบบันทึกสถานะ Inbound", 13, False, MUTED),
        ],
    )

    add_media_placeholder(
        s4,
        Inches(0.55),
        Inches(2.0),
        Inches(6.3),
        Inches(4.5),
        "INBOUND WEB REPORT",
        "วาง Screenshot / Video จากหน้าเว็บ Box Tracking\n(หน้ารายงานตอนรับเข้า)",
    )

    flow_in = [
        "1  Forklift ยกพาเลทเข้าคลัง",
        "2  เคลื่อนผ่าน Zebra RFID Gate",
        "3  Reader ตรวจจับ RFID บนกล่อง",
        "4  ส่งข้อมูลเข้า Box Tracking",
        "5  บันทึก Inbound และแสดงรายการ",
    ]
    add_rect(s4, Inches(7.15), Inches(2.0), Inches(5.6), Inches(4.5), NAVY_SOFT, line=ELECTRIC_DIM, line_w=Pt(1))
    add_textbox(s4, Inches(7.4), Inches(2.2), Inches(5.1), Inches(0.35), "ANIMATION SEQUENCE", size=12, bold=True, color=ELECTRIC)
    for i, line in enumerate(flow_in):
        add_textbox(
            s4,
            Inches(7.45),
            Inches(2.7) + Inches(i * 0.55),
            Inches(5.0),
            Inches(0.45),
            line,
            size=14,
            color=WHITE,
        )
    add_footer(s4, 4)

    # ─── SLIDE 5: Reports ─────────────────────────────────────────────
    s5 = prs.slides.add_slide(blank)
    add_full_bg_image(s5, ASSETS / "slide05-reports.jpg")
    add_dim_overlay(s5)
    add_pill(s5, Inches(0.55), Inches(0.3), Inches(3.0), Inches(0.34), "DASHBOARD & REPORTS")
    add_multiline(
        s5,
        Inches(0.55),
        Inches(0.7),
        Inches(12),
        Inches(1.0),
        [
            ("Box Tracking Reports", 30, True, WHITE),
            ("รายงาน Inbound / Outbound · สถานะกล่อง · ประวัติการเคลื่อนย้าย · ค้นหาด้วย Box ID", 13, False, MUTED),
        ],
    )

    add_media_placeholder(
        s5,
        Inches(0.55),
        Inches(1.9),
        Inches(8.4),
        Inches(4.7),
        "BOX TRACKING DASHBOARD",
        "วาง Screenshot / Video จาก Web Application จริง\n(ไม่ใส่ข้อมูลปลอม — ใช้ภาพหน้าจอระบบของคุณ)",
    )

    # right capability list
    caps = [
        ("Inbound / Outbound", "สรุปการเคลื่อนไหวผ่าน Gate"),
        ("สถานะกล่อง", "ในคลัง · ออก · สูญหาย"),
        ("ประวัติ RFID", "เหตุการณ์ที่ Gate อ่านได้"),
        ("ค้นหา Box ID", "ติดตามรายใบได้ทันที"),
    ]
    add_rect(s5, Inches(9.2), Inches(1.9), Inches(3.55), Inches(4.7), NAVY_SOFT, line=ELECTRIC_DIM, line_w=Pt(1))
    add_textbox(s5, Inches(9.4), Inches(2.1), Inches(3.2), Inches(0.35), "ลูกค้าเห็นอะไร", size=12, bold=True, color=ELECTRIC)
    for i, (t, d) in enumerate(caps):
        y = Inches(2.6) + Inches(i * 0.9)
        add_textbox(s5, Inches(9.45), y, Inches(3.1), Inches(0.3), t, size=13, bold=True, color=WHITE)
        add_textbox(s5, Inches(9.45), y + Inches(0.32), Inches(3.1), Inches(0.4), d, size=11, color=MUTED)

    add_footer(s5, 5)

    prs.save(OUT)
    print(f"Wrote {OUT}")


if __name__ == "__main__":
    build()
