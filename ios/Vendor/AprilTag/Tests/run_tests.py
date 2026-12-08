# Pose accuracy on synthetic pictures. Run from this folder: python3 run_tests.py
import subprocess, numpy as np, cv2, os, sys
here = os.path.dirname(os.path.abspath(__file__))
src = os.path.join(here, '..', 'Sources', 'AprilTagC')
exe = '/tmp/test_pose'
cfiles = [os.path.join(src, f) for f in os.listdir(src) if f.endswith('.c')] + \
         [os.path.join(src, 'common', f) for f in os.listdir(os.path.join(src, 'common')) if f.endswith('.c')]
subprocess.check_call(['gcc', '-std=gnu99', '-O2', '-w', '-DNDEBUG', '-I' + src + '/include', '-I' + src + '/include/common',
                       os.path.join(here, 'test_pose.c')] + cfiles + ['-lm', '-lpthread', '-o', exe])
def look_at(cam_dir_cutter, up=(0, 0, 1)):
    """Cutter rotation (cutter→camera) so the camera looks at the cutter from direction cam_dir."""
    f = -np.array(cam_dir_cutter, float); f /= np.linalg.norm(f)         # camera z (forward) in cutter frame
    upv = np.array(up, float); xr = np.cross(f, upv); xr /= np.linalg.norm(xr)   # camera x (right)
    yd = np.cross(f, xr)                                                  # camera y (down)
    return np.vstack([xr, yd, f])   # rows = camera axes in cutter frame → maps cutter to camera
cases = [
    ('left side, 45 cm',      (-1, 0.2, 0.15), 0.45, 0),
    ('right side, 40 cm',     (1, -0.1, 0.2), 0.40, 0),
    ('rear, 50 cm',           (0.1, 1, 0.3), 0.50, 0),
    ('left+rear corner',      (-1, 1, 0.3), 0.45, 0),
    ('right+rear corner',     (1, 1, 0.2), 0.45, 0),
    ('left, face-on, 55 cm',  (-1, 0, 0), 0.55, 0),
    ('left, 45 cm, blur 1.5', (-1, 0.3, 0.2), 0.45, 1.5),
    ('right, 60 cm',          (1, 0.3, -0.2), 0.60, 0),
]
fails = 0
for name, cam_dir, dist, blur in cases:
    R = look_at(cam_dir)
    center_cut = np.array([0, 0.05, 0.0])                      # aim at the tag area
    t = np.array([0.03, -0.02, dist]) - R @ center_cut
    rv, _ = cv2.Rodrigues(R)
    subprocess.check_call(['python3', os.path.join(here, 'synth.py'), '/tmp/s.pgm', *map(str, rv.ravel()), *map(str, t), str(blur)])
    out = subprocess.check_output([exe, '/tmp/s.pgm']).decode()
    lines = out.strip().split('\n')
    Rh = np.array(list(map(float, lines[1].split()[1:]))).reshape(3, 3)
    th = np.array(list(map(float, lines[2].split()[1:])))
    ang = np.degrees(np.arccos(np.clip((np.trace(Rh @ R.T) - 1) / 2, -1, 1)))
    tip = np.array([0, -0.0826, 0])   # guard contact face
    err_tip = np.linalg.norm((Rh @ tip + th) - (R @ tip + t)) * 1000
    ok = 'ok 1' in lines[0] and ang < 2 and err_tip < 5
    fails += not ok
    print(f"{'PASS' if ok else 'FAIL'} {name:24s} angle err {ang:5.2f} deg, guard tip err {err_tip:5.1f} mm | {lines[0]}")
print('failures:', fails); sys.exit(1 if fails else 0)
