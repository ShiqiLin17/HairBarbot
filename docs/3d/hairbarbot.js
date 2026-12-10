// HairBarbot 3D viewer: plays the assembly, then lets you inspect the model freely.
import * as THREE from "./vendor/three.module.min.js";
import { GLTFLoader } from "./vendor/GLTFLoader.js";
import { MeshoptDecoder } from "./vendor/meshopt_decoder.module.js";
import { OrbitControls } from "./vendor/OrbitControls.js";
import { RoomEnvironment } from "./vendor/RoomEnvironment.js";

const MM = 0.001; // the model is in metres, Z up, scalp side toward -Y
const PRINTED = 0x2b2d31; // the team's printed parts are black

// [node name, label, group, insertion offset in mm (the direction it goes on from), assembly order, printed?]
const PARTS = [
  ["flowbee_yellow_body", "Flowbee body", "Clipper", [0, 0, -45], 0, false],
  ["flowbee_black_chassis", "Flowbee handle", "Clipper", [0, 0, -45], 0, false],
  ["foot_long_rails", "Guide rails", "Frame", [0, -120, 0], 1, true],
  ["d22_bridge_mount", "Drive bridge", "Frame", [0, 0, 110], 2, true],
  ["n20_with_m4x55_screw", "N20 gearmotor + M4 × 55 lead screw", "Drive", [0, 120, 0], 3, false],
  ["d22_motor_cap", "Motor cap", "Frame", [0, 0, 70], 4, true],
  ["m4_nut_in_trap", "M4 captive nut", "Drive", [0, 0, 60], 5, false],
  ["guard_long_with_nut_and_fsr", "Outer guard", "Guard", [0, -140, 0], 6, true],
  ["duct_sleeve_S2_v2", "Duct sleeve S2", "Guard", [0, -100, 0], 7, true],
  ["duct_sleeve_S1_v2", "Duct sleeve S1", "Guard", [0, -120, 0], 8, true],
  ["fsr_sensors", "Force sensors (FSR)", "Sensing", [0, -80, 0], 9, false],
  ["fsr_pucks", "FSR pucks", "Sensing", [0, -95, 0], 10, true],
  ["top_pad_plug", "Top pad", "Sensing", [0, -105, 0], 11, true],
  ["bottom_pad_bar", "Bottom pad bar", "Sensing", [0, -105, -25], 12, true],
  ["printed_spacers_15mm", "15 mm spacers", "Electronics", [0, 0, 80], 13, true],
  ["maker_esp32_tray_complete", "Electronics tray", "Electronics", [0, 0, 120], 14, true],
  ["tray_left_bracket", "Left bracket", "Electronics", [-90, 0, 0], 15, true],
  ["maker_esp32_board", "Maker-ESP32", "Electronics", [0, 0, 150], 16, false],
  ["imu_board_27x20", "BNO055 IMU", "Electronics", [-100, 0, 0], 17, false],
  ["imu_headers_and_dupont", "IMU headers + leads", "Electronics", [-120, 0, 0], 18, false],
  ["tag_plate_left", "Tag plate, left (ID 0)", "Tracking", [-110, 0, 0], 19, true],
  ["tag_plate_right", "Tag plate, right (ID 1)", "Tracking", [110, 0, 0], 19.4, true],
  ["tag_plate_rear", "Tag plate, rear (ID 2)", "Tracking", [0, 110, 0], 19.8, true],
];
const TAGS = { tag_plate_left: [0, [-1, 0, 0]], tag_plate_right: [1, [1, 0, 0]], tag_plate_rear: [2, [0, 1, 0]] };
// Guard travel per mm of cut length (sleeves telescope at fixed ratios; from the two CAD assemblies)
const TRAVEL = { guard_long_with_nut_and_fsr: 1, m4_nut_in_trap: 1, fsr_pucks: 1, fsr_sensors: 1, top_pad_plug: 1,
  bottom_pad_bar: 1, duct_sleeve_S1_v2: 20.55 / 31.75, duct_sleeve_S2_v2: 10.4 / 31.75 };
const GUARD_MIN = 13;
const STEP_GAP = 0.34, STEP_DUR = 0.95; // seconds

const $ = (id) => document.getElementById(id);
const canvas = $("hb-canvas");
const reduceMotion = matchMedia("(prefers-reduced-motion: reduce)").matches;

/* ---------- Scene ---------- */
const renderer = new THREE.WebGLRenderer({ canvas, antialias: true, alpha: true });
renderer.setPixelRatio(Math.min(devicePixelRatio, 2));
renderer.toneMapping = THREE.NeutralToneMapping;
renderer.toneMappingExposure = 1.05;
renderer.shadowMap.enabled = true;
renderer.shadowMap.type = THREE.PCFSoftShadowMap;
const scene = new THREE.Scene();
const pmrem = new THREE.PMREMGenerator(renderer);
scene.environment = pmrem.fromScene(new RoomEnvironment(), 0.04).texture;
const camera = new THREE.PerspectiveCamera(30, 1, 0.002, 20);
camera.up.set(0, 0, 1);
const key = new THREE.DirectionalLight(0xffffff, 1.6);
key.castShadow = true;
key.shadow.mapSize.set(2048, 2048);
key.shadow.bias = -0.0002;
key.shadow.radius = 4;
scene.add(key, key.target);

const controls = new OrbitControls(camera, canvas);
controls.enableDamping = true;
controls.dampingFactor = 0.08;
controls.screenSpacePanning = true;
controls.zoomToCursor = true;
controls.autoRotateSpeed = 1.2;

const parts = {}; // name -> { obj, meshes, edges, home, offset, order, label, ... }
const byObject = new Map();
let model, center = new THREE.Vector3(), radius = 0.2;
const homeBox = new THREE.Box3();
let dirty = true;
const markDirty = () => { dirty = true; };
controls.addEventListener("change", markDirty);

/* ---------- Load ---------- */
const loader = new GLTFLoader();
loader.setMeshoptDecoder(MeshoptDecoder);
loader.load("hairbarbot.glb", (gltf) => {
  model = gltf.scene;
  const texLoader = new THREE.TextureLoader();
  for (const [name, label, group, off, order, printed] of PARTS) {
    const obj = model.getObjectByName(name + "__0") || model.getObjectByName(name);
    if (!obj) continue;
    const meshes = [];
    obj.traverse((m) => {
      if (!m.isMesh) return;
      const src = m.material;
      // Real-life colours: yellow Flowbee body, black everything else (electronics a touch glossier).
      // The guard is printed in yellow now; use the Flowbee body's yellow for it.
      const yellow = name === "flowbee_yellow_body" || name === "guard_long_with_nut_and_fsr";
      m.material = new THREE.MeshStandardMaterial({
        color: yellow ? new THREE.Color().setRGB(0.886, 0.533, 0.075, THREE.LinearSRGBColorSpace) : printed ? PRINTED : 0x1e1f23,
        roughness: yellow ? 0.5 : printed ? 0.72 : 0.42, metalness: yellow || printed ? 0 : 0.25,
        side: THREE.DoubleSide, transparent: true, emissive: 0x2563eb, emissiveIntensity: 0,
      });
      m.castShadow = m.receiveShadow = true;
      meshes.push(m);
    });
    const p = { obj, meshes, edges: [], home: obj.position.clone(), offset: new THREE.Vector3(...off).multiplyScalar(MM),
      order, label, group, printed, color: meshes[0] ? "#" + meshes[0].material.color.getHexString() : "#888", visible: true };
    parts[name] = p;
    byObject.set(obj, name);
    if (TAGS[name]) addTag(p, ...TAGS[name], texLoader);
  }
  scene.add(model);
  homeBox.setFromObject(model);
  const sphere = homeBox.getBoundingSphere(new THREE.Sphere());
  center.copy(sphere.center); radius = sphere.radius;
  addGround();
  buildTree();
  resize();
  setView("iso", false);
  $("status").hidden = true;
  playAssembly();
  queueEdges();
}, undefined, () => { $("status").textContent = "The model didn't load. Try refreshing."; });

// The real AprilTag (36h11, 40 mm) on the outer face of each plate.
function addTag(p, id, normal, texLoader) {
  const box = new THREE.Box3().setFromObject(p.obj);
  const n = new THREE.Vector3(...normal);
  const pos = box.getCenter(new THREE.Vector3());
  const half = box.getSize(new THREE.Vector3()).multiply(n).length() / 2;
  pos.addScaledVector(n, half + 0.15 * MM);
  const tex = texLoader.load(`tags/tag${id}.png`, markDirty);
  tex.colorSpace = THREE.SRGBColorSpace;
  tex.magFilter = THREE.NearestFilter;
  tex.anisotropy = renderer.capabilities.getMaxAnisotropy();
  const mat = new THREE.MeshStandardMaterial({ map: tex, roughness: 0.85, transparent: true, emissive: 0x2563eb, emissiveIntensity: 0 });
  const plane = new THREE.Mesh(new THREE.PlaneGeometry(48 * MM, 48 * MM), mat);
  plane.position.copy(pos);
  plane.up.set(0, 0, 1);
  plane.lookAt(pos.clone().add(n));
  plane.receiveShadow = true;
  // The node carries a quantization scale, so express the plane in its local space.
  p.obj.updateWorldMatrix(true, false);
  plane.updateMatrix();
  plane.matrix.premultiply(p.obj.matrixWorld.clone().invert());
  plane.matrix.decompose(plane.position, plane.quaternion, plane.scale);
  p.obj.add(plane);
  p.meshes.push(plane);
}

function addGround() {
  const size = radius * 8;
  const ground = new THREE.Mesh(new THREE.PlaneGeometry(size, size), new THREE.ShadowMaterial({ opacity: 0.16 }));
  ground.position.set(center.x, center.y, homeBox.min.z - 1 * MM);
  ground.receiveShadow = true;
  ground.raycast = () => {};
  scene.add(ground);
  key.position.set(center.x + radius * 1.2, center.y - radius * 1.6, center.z + radius * 3);
  key.target.position.copy(center);
  const c = key.shadow.camera;
  c.left = c.bottom = -radius * 1.6; c.right = c.top = radius * 1.6; c.near = radius * 0.5; c.far = radius * 8;
  c.updateProjectionMatrix();
}

// Feature edges, built a part at a time after first paint so the model shows up right away.
function queueEdges() {
  const list = Object.values(parts);
  const next = () => {
    const p = list.shift();
    if (!p) return;
    for (const m of p.meshes) {
      if (m.geometry.type === "PlaneGeometry") continue;
      const dark = p.label !== "Flowbee body" && p.label !== "Outer guard";
      const line = new THREE.LineSegments(new THREE.EdgesGeometry(m.geometry, 30),
        new THREE.LineBasicMaterial({ color: dark ? 0x8a9099 : 0x111318, transparent: true, opacity: dark ? 0.55 : 0.4 }));
      line.userData.base = dark ? 0.55 : 0.4;
      line.raycast = () => {};
      line.visible = $("edges").checked;
      m.add(line);
      p.edges.push(line);
    }
    markDirty();
    setTimeout(next, 0);
  };
  setTimeout(next, 60);
}

/* ---------- State: assembly, explode, guard length ---------- */
let animStart = -1;
let explode = 0, guardMM = GUARD_MIN;
const total = () => Math.max(...PARTS.map((p) => p[4])) * STEP_GAP + STEP_DUR;
const ease = (t) => (t <= 0 ? 0 : t >= 1 ? 1 : 1 - Math.pow(1 - t, 3));

function playAssembly() {
  animStart = performance.now();
  if (reduceMotion) animStart -= total() * 1000;
  markDirty();
}

function applyPose(now) {
  const t = animStart < 0 ? 1e9 : (now - animStart) / 1000;
  const op = $("xray").checked ? 0.22 : 1;
  for (const [name, p] of Object.entries(parts)) {
    const a = ease((t - p.order * STEP_GAP) / STEP_DUR);
    const spread = (1 - a) + explode * 0.65 * a;
    p.obj.position.copy(p.home).addScaledVector(p.offset, spread);
    if (TRAVEL[name]) p.obj.position.y -= TRAVEL[name] * (guardMM - GUARD_MIN) * MM;
    p.obj.visible = p.visible && a > 0.001;
    const fade = Math.min(1, a * 2.2) * op;
    for (const m of p.meshes) {
      m.material.opacity = fade;
      m.material.depthWrite = fade > 0.98;
    }
    for (const e of p.edges) e.material.opacity = e.userData.base * Math.min(1, a * 2.2) * (op < 1 ? 0.6 : 1);
  }
  return t < total();
}

/* ---------- Camera views ---------- */
const VIEWS = {
  iso: [1, -1.35, 0.95], front: [0, -1, 0.02], back: [0, 1, 0.02], left: [-1, 0, 0.02], right: [1, 0, 0.02],
  top: [0, -0.02, 1], bottom: [0, -0.02, -1],
};
let tween = null;
function fitDistance(r) {
  const fov = THREE.MathUtils.degToRad(camera.fov);
  const fit = Math.min(fov, 2 * Math.atan(Math.tan(fov / 2) * camera.aspect));
  return (r / Math.sin(fit / 2)) * (camera.aspect < 0.8 ? 0.86 : 1.02);
}
function flyTo(target, dir, dist, animate = true) {
  const fromT = controls.target.clone();
  const fromOff = camera.position.clone().sub(fromT);
  const toOff = dir.clone().normalize().multiplyScalar(dist);
  if (!animate || reduceMotion) {
    controls.target.copy(target); camera.position.copy(target).add(toOff); controls.update(); markDirty(); return;
  }
  tween = { t0: performance.now(), dur: 750, fromT, toT: target.clone(), fromOff, toOff };
}
function stepTween(now) {
  if (!tween) return false;
  const k = ease((now - tween.t0) / tween.dur);
  controls.target.lerpVectors(tween.fromT, tween.toT, k);
  const len = THREE.MathUtils.lerp(tween.fromOff.length(), tween.toOff.length(), k);
  const dir = tween.fromOff.clone().normalize().lerp(tween.toOff.clone().normalize(), k);
  if (dir.lengthSq() < 1e-6) dir.set(0, -1, 0.3);
  camera.position.copy(controls.target).addScaledVector(dir.normalize(), len);
  if (k >= 1) tween = null;
  return true;
}
function setView(name, animate = true) {
  flyTo(center, new THREE.Vector3(...VIEWS[name]), fitDistance(radius), animate);
}
document.querySelectorAll("[data-view]").forEach((b) => b.addEventListener("click", () => setView(b.dataset.view)));
$("replay").addEventListener("click", () => { explode = 0; $("explode").value = 0; $("explode-out").value = "0%"; playAssembly(); });

/* ---------- Display controls ---------- */
$("explode").addEventListener("input", (e) => { explode = e.target.value / 100; $("explode-out").value = `${e.target.value}%`; markDirty(); });
$("guard").addEventListener("input", (e) => { guardMM = +e.target.value; $("guard-out").value = `${Math.round(guardMM)} mm`; markDirty(); });
$("xray").addEventListener("change", markDirty);
$("edges").addEventListener("change", (e) => { for (const p of Object.values(parts)) p.edges.forEach((l) => (l.visible = e.target.checked)); markDirty(); });
$("spin").addEventListener("change", (e) => { controls.autoRotate = e.target.checked; markDirty(); });

let sectionAxis = "off", sectionFlip = false;
const clip = new THREE.Plane();
function updateSection() {
  $("section-row").hidden = sectionAxis === "off";
  if (sectionAxis === "off") { renderer.clippingPlanes = []; markDirty(); return; }
  const i = { x: 0, y: 1, z: 2 }[sectionAxis];
  const lo = homeBox.min.getComponent(i) - 0.005, hi = homeBox.max.getComponent(i) + 0.005;
  const at = lo + (hi - lo) * ($("section-pos").value / 1000);
  const n = new THREE.Vector3().setComponent(i, sectionFlip ? 1 : -1);
  clip.set(n, sectionFlip ? -at : at);
  renderer.clippingPlanes = [clip];
  markDirty();
}
document.querySelectorAll("#section-axis button").forEach((b) => b.addEventListener("click", () => {
  sectionAxis = b.dataset.axis;
  document.querySelectorAll("#section-axis button").forEach((x) => x.classList.toggle("on", x === b));
  updateSection();
}));
$("section-pos").addEventListener("input", updateSection);
$("section-flip").addEventListener("click", () => { sectionFlip = !sectionFlip; updateSection(); });

const toggle = $("panel-toggle");
const setPanel = (open) => { toggle.setAttribute("aria-expanded", open); $("panel-body").hidden = !open; };
toggle.addEventListener("click", () => setPanel(toggle.getAttribute("aria-expanded") !== "true"));
if (innerWidth <= 720) setPanel(false);

/* ---------- Parts tree and selection ---------- */
let selected = null;
function buildTree() {
  const ul = $("tree");
  let group = "";
  const groups = [...new Set(PARTS.map((p) => p[2]))];
  const ordered = [...PARTS].sort((a, b) => groups.indexOf(a[2]) - groups.indexOf(b[2]));
  for (const [name] of ordered) {
    const p = parts[name];
    if (!p) continue;
    if (p.group !== group) {
      group = p.group;
      const g = document.createElement("li"); g.className = "group"; g.textContent = group; ul.appendChild(g);
    }
    const li = document.createElement("li");
    li.className = "item";
    li.innerHTML = `<input type="checkbox" checked><span class="swatch" style="background:${p.color}"></span><button type="button"></button>`;
    li.querySelector("input").setAttribute("aria-label", `Show ${p.label}`);
    li.querySelector("button").textContent = p.label;
    li.querySelector("input").addEventListener("change", (e) => setVisible(name, e.target.checked));
    li.querySelector("button").addEventListener("click", () => select(selected === name ? null : name));
    p.row = li;
    ul.appendChild(li);
  }
}
function setVisible(name, on) {
  parts[name].visible = on;
  parts[name].row.querySelector("input").checked = on;
  markDirty();
}
function select(name) {
  if (selected) { parts[selected].meshes.forEach((m) => (m.material.emissiveIntensity = 0)); parts[selected].row.classList.remove("sel"); }
  selected = name;
  $("selected").hidden = !name;
  if (name) {
    const p = parts[name];
    p.meshes.forEach((m) => (m.material.emissiveIntensity = 0.22));
    p.row.classList.add("sel");
    p.row.scrollIntoView({ block: "nearest" });
    $("selected-name").textContent = p.label;
  }
  markDirty();
}
$("sel-clear").addEventListener("click", () => select(null));
$("sel-hide").addEventListener("click", () => { if (selected) { setVisible(selected, false); select(null); } });
$("sel-isolate").addEventListener("click", () => {
  if (!selected) return;
  for (const n of Object.keys(parts)) setVisible(n, n === selected);
  $("sel-focus").click();
});
$("sel-focus").addEventListener("click", () => {
  if (!selected || !parts[selected].visible) return;
  const s = new THREE.Box3().setFromObject(parts[selected].obj).getBoundingSphere(new THREE.Sphere());
  flyTo(s.center, camera.position.clone().sub(controls.target), fitDistance(Math.max(s.radius, 0.012)) * 1.15);
});
$("show-all").addEventListener("click", () => { for (const n of Object.keys(parts)) setVisible(n, true); });

const ray = new THREE.Raycaster();
const ndc = new THREE.Vector2();
function partAt(x, y) {
  if (!model) return null;
  ndc.set((x / innerWidth) * 2 - 1, -(y / innerHeight) * 2 + 1);
  ray.setFromCamera(ndc, camera);
  for (const hit of ray.intersectObject(model, true)) {
    if (renderer.clippingPlanes.length && clip.distanceToPoint(hit.point) < 0) continue;
    let o = hit.object;
    while (o && !byObject.has(o)) o = o.parent;
    if (o && o.visible) return byObject.get(o);
  }
  return null;
}
let down = null;
canvas.addEventListener("pointerdown", (e) => {
  down = [e.clientX, e.clientY];
  $("hint").classList.add("gone");
  tween = null;
});
canvas.addEventListener("pointerup", (e) => {
  if (down && Math.hypot(e.clientX - down[0], e.clientY - down[1]) < 5) select(partAt(e.clientX, e.clientY));
  down = null;
});
canvas.addEventListener("dblclick", () => { if (selected) $("sel-focus").click(); });
const tip = $("tip");
let hoverQueued = null;
canvas.addEventListener("pointermove", (e) => {
  if (e.pointerType !== "mouse" || e.buttons) { tip.hidden = true; return; }
  hoverQueued = [e.clientX, e.clientY];
});
canvas.addEventListener("pointerleave", () => { tip.hidden = true; hoverQueued = null; });
function updateHover() {
  if (!hoverQueued) return;
  const [x, y] = hoverQueued; hoverQueued = null;
  const name = partAt(x, y);
  tip.hidden = !name;
  if (name) { tip.textContent = parts[name].label; tip.style.left = `${x + 14}px`; tip.style.top = `${y + 14}px`; }
}

/* ---------- Loop ---------- */
function resize() {
  renderer.setSize(innerWidth, innerHeight, false);
  camera.aspect = innerWidth / innerHeight;
  camera.updateProjectionMatrix();
  markDirty();
}
addEventListener("resize", resize);

function loop(now) {
  requestAnimationFrame(loop);
  if (!model) return;
  const animating = applyPose(now);
  const moving = stepTween(now);
  const changed = controls.update();
  updateHover();
  if (animating || moving || changed || dirty || controls.autoRotate) {
    renderer.render(scene, camera);
    dirty = false;
  }
}
requestAnimationFrame(loop);

// Lets a recorder step the assembly to a given time (seconds) for preview captures.
window.__hb = { at(t) { animStart = performance.now() - t * 1000; markDirty(); }, duration: total };
