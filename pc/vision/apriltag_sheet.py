"""Exact-size PDF of the cutter's AprilTags (36h11, ids 0 left, 1 right, 2 back).
Usage: python3 vision/apriltag_sheet.py 40      (black square edge in mm; the cut-out with its white
border is 10/8 of that, so 40 -> 50 mm total). Set TAG_SIZE_MM in config.py to the black square.  -> apriltags_36h11_40mm.pdf
"""
import sys, cv2, numpy as np
from reportlab.lib.pagesizes import letter
from reportlab.lib.units import mm
from reportlab.pdfgen import canvas
size = float(sys.argv[1]) if len(sys.argv) > 1 else 40.0      # black square edge, mm
out = sys.argv[2] if len(sys.argv) > 2 else f"apriltags_36h11_{size:g}mm.pdf"
d = cv2.aruco.getPredefinedDictionary(cv2.aruco.DICT_APRILTAG_36h11)
names = {0: "LEFT side", 1: "RIGHT side", 2: "BACK"}
W, H = letter
c = canvas.Canvas(out, pagesize=letter)
c.setFont("Helvetica-Bold", 13); c.drawString(15*mm, H-18*mm, f"HairBarbot AprilTags 36h11, black square = {size:g} mm")
c.setFont("Helvetica", 9)
c.drawString(15*mm, H-24*mm, f"Print at 100% / Actual size (NOT 'Fit to page'). Each cut-out (white border included) is {size*10/8:g} mm. Check the bar below is exactly 50 mm.")
c.drawString(15*mm, H-29*mm, "Cut along the grey line: keep the white border around the black square (the camera needs it).")
# 50 mm check bar
y0 = H-42*mm
c.setLineWidth(0.6); c.line(15*mm, y0, 65*mm, y0)
for k in range(6): c.line((15+10*k)*mm, y0-2*mm, (15+10*k)*mm, y0+2*mm)
c.drawString(68*mm, y0-1*mm, "50 mm")
cell = size/8.0
x, y = 15*mm, y0 - 12*mm - (size+2*cell)*mm
for i in (0, 1, 2):
    bits = cv2.aruco.generateImageMarker(d, i, 8)        # 8x8 cells incl. black border
    if x + (size+2*cell)*mm > W - 10*mm:
        x = 15*mm; y -= (size + 2*cell + 16)*mm
    ox, oy = x + cell*mm, y + cell*mm
    c.setStrokeColorRGB(.6,.6,.6); c.setDash(2,2); c.setLineWidth(.4)
    c.rect(x, y, (size+2*cell)*mm, (size+2*cell)*mm, fill=0)   # cut line, 1 cell white margin
    c.setDash(); c.setFillColorRGB(0,0,0)
    for r in range(8):
        for col in range(8):
            if bits[r, col] == 0:
                c.rect(ox+col*cell*mm, oy+(7-r)*cell*mm, cell*mm+0.05, cell*mm+0.05, stroke=0, fill=1)
    c.setFont("Helvetica", 9)
    c.drawString(x, y-5*mm, f"ID {i}  ->  {names[i]}")
    x += (size + 2*cell + 12)*mm
c.showPage(); c.save(); print(out)
