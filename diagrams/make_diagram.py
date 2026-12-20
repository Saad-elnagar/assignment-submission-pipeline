#!/usr/bin/env python3
"""Generates diagrams/architecture.svg (and the PNG next to it) for the
student assignment submission pipeline: Student -> S3 -> SNS -> SQS -> Instructors / Staff,
with the IAM band underneath."""

import pathlib

W, H = 1680, 1000

INK = "#1b2430"
MUTED = "#5b6775"
BG = "#f6f8fb"
CARD = "#ffffff"

# palette
CLI_C, CLI_B = "#e9eefc", "#3b5bdb"
S3_C,  S3_B  = "#fff1e6", "#e8590c"
SNS_C, SNS_B = "#f4ecff", "#7048e8"
SQS_C, SQS_B = "#e6f6ef", "#0ca678"
CON_C, CON_B = "#eef1f5", "#495057"
IAM_C, IAM_B = "#fdf2f2", "#c92a2a"

parts = []
add = parts.append


def esc(t):
    return (t.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;"))


def box(x, y, w, h, fill, stroke, r=14, dash=None, width=2):
    d = f' stroke-dasharray="{dash}"' if dash else ""
    add(f'<rect x="{x}" y="{y}" width="{w}" height="{h}" rx="{r}" ry="{r}" '
        f'fill="{fill}" stroke="{stroke}" stroke-width="{width}"{d} />')


def text(x, y, s, size=15, weight="400", fill=INK, anchor="start", spacing="0", family=None):
    fam = family or "'DejaVu Sans','Liberation Sans',Arial,sans-serif"
    add(f'<text x="{x}" y="{y}" font-family="{fam}" font-size="{size}" font-weight="{weight}" '
        f'fill="{fill}" text-anchor="{anchor}" letter-spacing="{spacing}">{esc(s)}</text>')


def badge(cx, cy, n, color):
    add(f'<circle cx="{cx}" cy="{cy}" r="15" fill="{color}" />')
    add(f'<text x="{cx}" y="{cy + 6}" font-family="\'DejaVu Sans\',Arial,sans-serif" font-size="16" '
        f'font-weight="700" fill="#ffffff" text-anchor="middle">{n}</text>')


def arrow(x1, y1, x2, y2, color=INK, dash=None, width=2.4, marker="arrow"):
    d = f' stroke-dasharray="{dash}"' if dash else ""
    add(f'<line x1="{x1}" y1="{y1}" x2="{x2}" y2="{y2}" stroke="{color}" stroke-width="{width}" '
        f'stroke-linecap="round" marker-end="url(#{marker})"{d} />')


# ---------------------------------------------------------------- background
add(f'<rect x="0" y="0" width="{W}" height="{H}" fill="{BG}" />')
add('<defs>')
add('<marker id="arrow" viewBox="0 0 12 12" refX="10" refY="6" markerWidth="7" markerHeight="7" '
    'orient="auto-start-reverse"><path d="M 0 0 L 12 6 L 0 12 z" fill="#1b2430"/></marker>')
add('<marker id="arrowSoft" viewBox="0 0 12 12" refX="10" refY="6" markerWidth="7" markerHeight="7" '
    'orient="auto-start-reverse"><path d="M 0 0 L 12 6 L 0 12 z" fill="#868e96"/></marker>')
add('<filter id="sh" x="-20%" y="-20%" width="150%" height="150%">'
    '<feDropShadow dx="0" dy="2" stdDeviation="3" flood-color="#1b2430" flood-opacity="0.10"/></filter>')
add('</defs>')

# ---------------------------------------------------------------- title
text(50, 58, "Student assignment submission system", 36, "700")
text(50, 92, "Student uploads an assignment file  \u2192  S3  \u2192  SNS  \u2192  SQS  \u2192  instructors and staff  \u00b7  "
             "cloud computing course project  \u00b7  one upload, two independent consumers",
     16.5, "400", MUTED)
add(f'<line x1="50" y1="116" x2="{W-50}" y2="116" stroke="#dde3ea" stroke-width="2" />')

# ---------------------------------------------------------------- geometry
Y_MID = 452
Q_TOP = 232
Q_BOT = 668

CLI_X, CLI_W, CLI_H = 40, 250, 150
S3_X, S3_W, S3_H = 370, 275, 200
SNS_X, SNS_W, SNS_H = 720, 290, 180
SQS_X, SQS_W, SQS_H = 1085, 270, 150
CON_X, CON_W, CON_H = 1430, 220, 130

# ---------------------------------------------------------------- 1. student
y = Y_MID - CLI_H // 2
add(f'<g filter="url(#sh)">')
box(CLI_X, y, CLI_W, CLI_H, CLI_C, CLI_B)
add('</g>')
text(CLI_X + 20, y + 34, "Student", 19, "700")
text(CLI_X + 20, y + 62, "uploads the assignment file", 13.5, "400", MUTED)
text(CLI_X + 20, y + 92, "aws s3api put-object", 14, "600", "#243b8f")
text(CLI_X + 20, y + 114, "PowerShell 7 + AWS CLI", 13, "400", MUTED)

# ---------------------------------------------------------------- 2. S3
y = Y_MID - S3_H // 2
add(f'<g filter="url(#sh)">')
box(S3_X, y, S3_W, S3_H, S3_C, S3_B)
add('</g>')
text(S3_X + 20, y + 36, "Amazon S3", 19, "700")
text(S3_X + 20, y + 64, "assignment-submissions-bucket", 12.5, "600", "#a8380a")
text(S3_X + 20, y + 94, "stores the submitted assignment", 13.5, "400", MUTED)
add(f'<line x1="{S3_X+20}" y1="{y+112}" x2="{S3_X+S3_W-20}" y2="{y+112}" stroke="{S3_B}" stroke-opacity="0.35" stroke-width="1.5" />')
text(S3_X + 20, y + 138, "notification: s3:ObjectCreated:*", 13, "500", "#a8380a")
text(S3_X + 20, y + 160, "prefix filter: submissions/", 13, "500", "#a8380a")

# ---------------------------------------------------------------- 3. SNS
y = Y_MID - SNS_H // 2
add(f'<g filter="url(#sh)">')
box(SNS_X, y, SNS_W, SNS_H, SNS_C, SNS_B)
add('</g>')
text(SNS_X + 20, y + 36, "Amazon SNS", 19, "700")
text(SNS_X + 20, y + 64, "assignment-submission-uploaded", 12.5, "600", "#5f3dc4")
text(SNS_X + 20, y + 94, "sends one notification about the", 13.5, "400", MUTED)
text(SNS_X + 20, y + 114, "new file to every subscription", 13.5, "400", MUTED)
add(f'<line x1="{SNS_X+20}" y1="{y+132}" x2="{SNS_X+SNS_W-20}" y2="{y+132}" stroke="{SNS_B}" stroke-opacity="0.35" stroke-width="1.5" />')
text(SNS_X + 20, y + 156, "2 subscriptions (fan-out)", 13, "500", "#5f3dc4")

# ---------------------------------------------------------------- 4. queues
for qy, title, name, extra in (
        (Q_TOP, "Amazon SQS  \u00b7  instructor", "assignment-instructor-queue", "the instructor grades the file"),
        (Q_BOT, "Amazon SQS  \u00b7  staff", "assignment-staff-queue", "staff record it, never read it")):
    y = qy - SQS_H // 2
    add(f'<g filter="url(#sh)">')
    box(SQS_X, y, SQS_W, SQS_H, SQS_C, SQS_B)
    add('</g>')
    text(SQS_X + 20, y + 34, title, 15.5, "700")
    text(SQS_X + 20, y + 60, name, 13, "600", "#087f5b")
    text(SQS_X + 20, y + 86, extra, 13, "400", MUTED)
    text(SQS_X + 20, y + 112, "visibility timeout 30 s", 13, "400", MUTED)

# ---------------------------------------------------------------- 5. consumers
for cy, title, l1, l2 in (
        (Q_TOP, "Instructors", "receive the notification,", "download the file to grade"),
        (Q_BOT, "Staff", "receive the notification,", "record the submission")):
    y = cy - CON_H // 2
    add(f'<g filter="url(#sh)">')
    box(CON_X, y, CON_W, CON_H, CON_C, CON_B)
    add('</g>')
    text(CON_X + 20, y + 34, title, 17, "700")
    text(CON_X + 20, y + 62, l1, 13, "400", MUTED)
    text(CON_X + 20, y + 82, l2, 13, "400", MUTED)
    text(CON_X + 20, y + 108, "DeleteMessage", 13, "600", "#343a40")

# ---------------------------------------------------------------- arrows
# 1 student -> S3
arrow(CLI_X + CLI_W, Y_MID, S3_X - 4, Y_MID)
badge((CLI_X + CLI_W + S3_X) // 2, Y_MID - 30, 1, CLI_B)
text((CLI_X + CLI_W + S3_X) // 2, Y_MID + 26, "upload", 12, "500", MUTED, "middle")

# 2 S3 -> SNS
arrow(S3_X + S3_W, Y_MID, SNS_X - 4, Y_MID, S3_B)
badge((S3_X + S3_W + SNS_X) // 2, Y_MID - 30, 2, S3_B)
text((S3_X + S3_W + SNS_X) // 2, Y_MID + 26, "event", 12, "500", MUTED, "middle")

# 3 SNS -> both queues
arrow(SNS_X + SNS_W - 10, Y_MID - 45, SQS_X - 4, Q_TOP + 10, SNS_B)
arrow(SNS_X + SNS_W - 10, Y_MID + 45, SQS_X - 4, Q_BOT - 10, SNS_B)
badge(SNS_X + SNS_W + 8, Y_MID - 118, 3, SNS_B)
badge(SNS_X + SNS_W + 8, Y_MID + 118, 3, SNS_B)

# 4 queue -> consumer (forward) and 5 consumer -> queue (delete, dashed back)
arrow(SQS_X + SQS_W, Q_TOP - 22, CON_X - 4, Q_TOP - 22, SQS_B)
badge((SQS_X + SQS_W + CON_X) // 2, Q_TOP - 52, 4, SQS_B)
arrow(CON_X - 4, Q_TOP + 30, SQS_X + SQS_W + 4, Q_TOP + 30, "#868e96", dash="7 6", marker="arrowSoft")
badge((SQS_X + SQS_W + CON_X) // 2, Q_TOP + 60, 5, "#868e96")

arrow(SQS_X + SQS_W, Q_BOT - 22, CON_X - 4, Q_BOT - 22, SQS_B)
badge((SQS_X + SQS_W + CON_X) // 2, Q_BOT - 52, 4, SQS_B)
arrow(CON_X - 4, Q_BOT + 30, SQS_X + SQS_W + 4, Q_BOT + 30, "#868e96", dash="7 6", marker="arrowSoft")
badge((SQS_X + SQS_W + CON_X) // 2, Q_BOT + 60, 5, "#868e96")

# ---------------------------------------------------------------- IAM band
IAM_Y, IAM_H = 768, 74
add(f'<g filter="url(#sh)">')
box(370, IAM_Y, 980, IAM_H, IAM_C, IAM_B, r=12)
add('</g>')
text(396, IAM_Y + 30, "IAM", 16, "700", "#a61e1e")
text(440, IAM_Y + 30, "assignment-pipeline-policy", 14, "600", "#5b6775")
text(1326, IAM_Y + 30, "manages users and permissions", 12.5, "500", MUTED, "end")
text(396, IAM_Y + 56, "s3:PutObject \u00b7 s3:GetObject \u00b7 sns:Publish \u00b7 sqs:ReceiveMessage \u00b7 sqs:DeleteMessage \u00b7 sqs:GetQueueAttributes",
     12.5, "400", MUTED)
text(1326, IAM_Y + 56, "role assignment-consumer-role", 12.5, "500", MUTED, "end")

# ---------------------------------------------------------------- legend
LEG_Y = 872
text(50, LEG_Y - 8, "WHAT THE NUMBERS MEAN", 12, "700", MUTED, spacing="1.5")
legend = [
    ("1", "The student uploads the assignment file to S3 under submissions/."),
    ("2", "The bucket notification publishes one ObjectCreated event to the SNS topic."),
    ("3", "SNS fans that one notification out: each queue gets its own copy."),
    ("4", "Instructors and staff each poll only their own queue with ReceiveMessage."),
    ("5", "The consumer deletes the message with its ReceiptHandle, so it is gone for good."),
]
for i, (n, s) in enumerate(legend):
    col = i // 3
    row = i % 3
    x = 50 + col * 620
    yy = LEG_Y + 18 + row * 26
    badge(x + 8, yy - 5, n, "#495057")
    text(x + 32, yy, s, 13.5, "400", "#2b3440")

# ---------------------------------------------------------------- local note
NX, NY, NW, NH = 1290, 848, 340, 104
box(NX, NY, NW, NH, "#ffffff", "#adb5bd", r=12, dash="6 5", width=1.6)
text(NX + 20, NY + 30, "Runs entirely on this machine", 14, "700")
text(NX + 20, NY + 54, "Floci AWS emulator in Docker", 13, "400", MUTED)
text(NX + 20, NY + 74, "http://localhost:4566", 13, "600", "#243b8f")
text(NX + 20, NY + 94, "AWS CLI \u2014endpoint-url", 12.5, "400", MUTED)

svg = f'''<?xml version="1.0" encoding="UTF-8"?>
<svg xmlns="http://www.w3.org/2000/svg" width="{W}" height="{H}" viewBox="0 0 {W} {H}">
{chr(10).join(parts)}
</svg>
'''

here = pathlib.Path(__file__).resolve().parent
out = here / "architecture.svg"
out.write_text(svg, encoding="utf-8")
print("wrote", out, len(svg), "bytes")

try:
    import cairosvg
    png = here / "architecture.png"
    cairosvg.svg2png(url=str(out), write_to=str(png), output_width=W * 2, output_height=H * 2)
    print("wrote", png)
except Exception as exc:  # PNG is a convenience copy; the SVG is the source
    print("PNG not regenerated:", exc)
