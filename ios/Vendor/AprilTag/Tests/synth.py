# Renders the cutter's three tags into a grayscale picture for a known pose, for test_pose.c.
# Usage: python3 synth.py out.pgm rx ry rz tx ty tz [blur]
#   r = cutter rotation (rotation vector, radians) in the camera frame (x right, y down, z forward)
#   t = cutter origin in the camera frame (meters)
import sys, cv2, numpy as np
W, H = 1280, 720
K = np.array([[1050.0, 0, 640.0], [0, 1050.0, 360.0], [0, 0, 1]])
SIZE = 0.040
# tag center, printed-left (x), printed-up (y), in the cutter frame (meters); rotation 0 convention
TAGS = {
    0: ((-0.05355, 0.049, -0.006), (0, 1, 0), (0, 0, 1)),
    1: ((0.05355, 0.049, -0.006), (0, -1, 0), (0, 0, 1)),
    2: ((0.0, 0.0819, 0.047), (1, 0, 0), (0, 0, 1)),
}
out = sys.argv[1]
rv = np.array(list(map(float, sys.argv[2:5])))
t = np.array(list(map(float, sys.argv[5:8])))
blur = float(sys.argv[8]) if len(sys.argv) > 8 else 0
R, _ = cv2.Rodrigues(rv)
img = np.full((H, W), 90, np.uint8)
d = cv2.aruco.getPredefinedDictionary(cv2.aruco.DICT_APRILTAG_36h11)
cam_center = -R.T @ t
for tid, (c, x, y) in TAGS.items():
    c, x, y = map(np.array, (c, x, y))
    z = np.cross(x, y)
    # visible only if the camera is on the outside (opposite to z, which points into the plate)
    if np.dot(cam_center - c, -z) <= 0: continue
    S = 400
    tex = np.full((S, S), 255, np.uint8)
    m = cv2.aruco.generateImageMarker(d, tid, 320)   # black square = 320 px = SIZE
    tex[40:360, 40:360] = m                          # white border of one cell (5 mm)
    full = SIZE * S / 320
    right, up = -x, y
    src, dst = [], []
    for (u, v) in [(0, 0), (S, 0), (S, S), (0, S)]:
        P = c + (u / S - 0.5) * full * right + (0.5 - v / S) * full * up
        pc = R @ P + t
        src.append((u, v)); dst.append((K[0, 0] * pc[0] / pc[2] + K[0, 2], K[1, 1] * pc[1] / pc[2] + K[1, 2]))
    Hm = cv2.getPerspectiveTransform(np.float32(src), np.float32(dst))
    warped = cv2.warpPerspective(tex, Hm, (W, H), flags=cv2.INTER_LINEAR, borderValue=0)
    mask = cv2.warpPerspective(np.full((S, S), 255, np.uint8), Hm, (W, H), flags=cv2.INTER_NEAREST, borderValue=0)
    img[mask > 0] = warped[mask > 0]
if blur > 0: img = cv2.GaussianBlur(img, (0, 0), blur)
noise = np.random.default_rng(1).normal(0, 2, img.shape)
img = np.clip(img + noise, 0, 255).astype(np.uint8)
cv2.imwrite(out, img)
