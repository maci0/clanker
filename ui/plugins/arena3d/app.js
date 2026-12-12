/*
 * Arena v2: the same judged debate as features/arena.js, staged in 3D.
 *
 * Same contract as the 2D canvas: purely decorative (aria-hidden), carries
 * nothing the transcript and #arena-status do not carry in words, honours
 * reduced motion by rendering one still frame with no loop, reads its whole
 * palette from the active theme's tokens, and never leaves a rAF running
 * while the view is hidden. three.js is vendored (script-src 'self') and
 * loaded lazily on first toggle, so sessions that never open 3D never pay
 * for it.
 *
 * The scene: a ringed disc floating in fog. One geometric avatar per
 * combatant — a different platonic-ish solid per index, colour from the same
 * --chat-hue enamel the 2D view and Fleet use, so a combatant keeps its
 * colour across every view. HP is a depleting arc under each avatar. Moves play as
 * effects: attack/counter fire a glowing bolt along an arc, block flashes a
 * shield shell, final_stand raises a light pillar, a concession sinks the
 * avatar, and an elimination shatters it into particles that drain into the
 * centre — the compactor's job, done as a vortex.
 */

import { reducedMotion } from "/webui/core/vendor.js";
import { peerColor, themeToken } from "/webui/core/utils.js";
import { lastMove } from "/webui/features/arena.js";

/**
 * @typedef {{ group: any, body: any, hp: any, base: any, color: any, hpFrac: number, out: boolean,
 *   shattered?: boolean, crowned?: boolean, sink?: number }} Avatar
 * @typedef {{ az: number, el: number, r: number, auto: boolean,
 *   drag: { x: number, y: number, az: number, el: number } | null }} Orbit
 * @typedef {{ host: any, renderer: any, scene: any, camera: any, avatars: Avatar[],
 *   effects: Array<() => boolean>, raf: number | null, clock: number, last: number, orbit: Orbit,
 *   match: any, lastMoveKey: string, shattered: object, disposables: any[],
 *   labelTex: Map<string, any>, labelOwned: Set<any>, fxLights: any[], sizeW: number, sizeH: number,
 *   observer: ResizeObserver | null, onResize: (() => void) | null,
 *   onContextLost: (() => void) | null, ringMat?: any, haloMat?: any, floor?: any, amb?: any,
 *   key?: any, rim?: any, bgColor?: any, fog?: any }} Stage
 */

var THREE = null;
/** @type {Stage | null} */
var S = null; // live scene state, null when unmounted

/* The combatant's cabinet enamel as a three colour, so a lit material in the
   3D stage is the same colour the 2D canvas, Fleet and the board give that
   name. This hashed a raw hue and let three paint it at its own lightness,
   which is how a name here was a colour nowhere else and not the panel's. */
const colorFor = (name) => new THREE.Color(peerColor(name)),
  loadThree = () => {
    if (THREE) { return Promise.resolve(THREE); }

    return import("/webui/vendor/three.module.min.js").then(function (mod) {
      THREE = mod;

      return THREE;
    });
  },
  pal = () => ({
    bg: themeToken("--surface-2"),
    fg: themeToken("--fg"),
    rule: themeToken("--rule"),
    ok: themeToken("--ok"),
    warn: themeToken("--warn"),
    danger: themeToken("--danger"),
    accent: themeToken("--accent")
  });

/* ------------------------------------------------------------- avatar text */

// Label sprites are canvas textures: three has no text, and HTML overlays
// would fight the WebGL canvas for layout. 128px canvas, theme fg.
/* One canvas texture per (label, colour): a rebuild for a new match used to
   rasterise and upload a fresh 256x64 texture per combatant, and the old
   ones were never disposed. Cached on the scene; the cache is emptied (and
   disposed) on rebuild, and a same-scene retheme drops the outgoing colour
   too, so a shared cached texture is never double-disposed. */
function labelSprite(text, color) {
  const name = String(text).slice(0, 16);
  const key = `${name}|${color}`;
  let tex = S?.labelTex.get(key);

  if (!tex) {
    const cv = document.createElement("canvas");

    cv.width = 256; cv.height = 64;
    const ctx = cv.getContext("2d");

    ctx.font = "600 28px ui-monospace, monospace";
    ctx.textAlign = "center";
    ctx.textBaseline = "middle";
    ctx.fillStyle = color;
    ctx.fillText(name, 128, 32);
    tex = new THREE.CanvasTexture(cv);
    tex.colorSpace = THREE.SRGBColorSpace;

    if (S) { S.labelTex.set(key, tex); S.labelOwned.add(tex); }
  }

  var mat = new THREE.SpriteMaterial({ map: tex, transparent: true, depthWrite: false });
  var sp = new THREE.Sprite(mat);
  sp.scale.set(2.4, 0.6, 1);

  return sp;
}

/* Shared effect geometry: bolt/shield/pillar shapes are identical for every
   move, so creating a fresh BufferGeometry (and GPU upload) per effect was
   pure churn. One instance each for the scene's life; disposed at unmount.
   The 12 spokes likewise shared one geometry and one material. */
var sharedGeo = {};

function effectGeo(name, make) {
  if (!sharedGeo[name]) { sharedGeo[name] = make(); track(sharedGeo[name]); }

  return sharedGeo[name];
}

// One solid per slot: the shape is identity the way the colour is.
function avatarGeometry(i) {
  switch (i % 6) {
    case 0: return new THREE.IcosahedronGeometry(0.55, 0);
    case 1: return new THREE.OctahedronGeometry(0.62, 0);
    case 2: return new THREE.TorusKnotGeometry(0.34, 0.12, 64, 8);
    case 3: return new THREE.DodecahedronGeometry(0.55, 0);
    case 4: return new THREE.ConeGeometry(0.5, 0.9, 6);
    default: return new THREE.TetrahedronGeometry(0.66, 0);
  }
}

/* ------------------------------------------------------------------ mount */

export function mountArena3D(host) {
  if (S) { return Promise.resolve(); }

  return loadThree().then(function () {
    try {
      return mountStage(host);
    } catch (error) {
      /*
       * No WebGL context (old browser, GPU blocklist): reject by name so
       * ensure3d's catch falls back to the 2D stage, and leave no
       * half-built scene state referencing a renderer that never existed.
       */
      S = null;
      throw new Error("WebGL unavailable: " + (error && error.message ? error.message : String(error)), { cause: error });
    }
  });
}

/* Which device answered, for the record: a GPU-time claim is only valid
   for one GPU/driver/clock, and `powerPreference` is a hint the browser
   may ignore, so the stage's key field is what the context actually used.
   Read once at mount, never per frame; masked (null) where the debug
   extension is unavailable, which the log says rather than inventing a
   name. The driver version rides VERSION (the only browser-visible
   driver string) and the clock level is recorded as unpinned: WebGL
   exposes no clock reading and no pin, so a stored number must not be
   read later as a pinned one. This is a record for anyone who later
   times this stage, not a measurement of it, and the log line is the
   only output. */
/** @param {WebGLRenderingContext} gl The context the renderer drew with. */
function gpuKeyOf(gl) {
  let vendor = "(unknown)";

  const ext = (() => {
    // oxlint-disable-next-line @rikalabs/no-silent-catch-fallback -- a failed extension probe means no unmasked names (null, so the key reads masked) by design; rethrowing would abort the mount over a diagnostic
    try { return gl.getExtension("WEBGL_debug_renderer_info"); } catch { return null; }
  })(), param = (pname) => {
    try {
      const v = gl.getParameter(pname);

      return String(v) === v && v !== "" ? v : "(unknown)";
    // oxlint-disable-next-line @rikalabs/no-silent-catch-fallback -- a failed WebGL probe reads as "(unknown)" in the GPU key by design; rethrowing would abort the mount over a diagnostic
    } catch { return "(unknown)"; }
  }, rendererName = param(ext ? ext.UNMASKED_RENDERER_WEBGL : gl.RENDERER);

  if (ext) {
    // oxlint-disable-next-line @rikalabs/no-silent-catch-fallback -- a failed WebGL probe reads as "(unknown)" in the GPU key by design; rethrowing would abort the mount over a diagnostic
    try { vendor = String(gl.getParameter(ext.UNMASKED_VENDOR_WEBGL) || "(unknown)"); } catch { vendor = "(unknown)"; }
  }

  return { vendor, renderer: rendererName, version: param(gl.VERSION), clock: "unpinned", masked: !ext };
}

function mountStage(host) {
  const w = Math.max(1, host.clientWidth || 640);

  const h = Math.max(240, Math.round(w * 0.45)),
    /* Low-power preference, no preserved drawing buffer: the stage redraws
       every rAF while visible and nothing reads the buffer back, so both
       defaults (desktop GPU, preserved buffer) only cost power and memory. */
    renderer = new THREE.WebGLRenderer({ antialias: true, alpha: false, powerPreference: "low-power", preserveDrawingBuffer: false });

  const gpu = gpuKeyOf(renderer.getContext()),
    scene = new THREE.Scene();

  const camera = new THREE.PerspectiveCamera(42, w / h, 0.1, 100);

  // oxlint-disable-next-line no-console -- the GPU-key line is the feature (the record a GPU-time claim cites), pinned by arena3d.test.mjs
  console.info("[arena3d] gpu key vendor=" + gpu.vendor + " renderer=" + gpu.renderer + " version=" + gpu.version + " clock=" + gpu.clock + " unmasked=" + (!gpu.masked));
  renderer.setPixelRatio(Math.min(window.devicePixelRatio || 1, 2));
  renderer.setSize(w, h);
  renderer.domElement.style.width = "100%";
  renderer.domElement.style.height = "auto";
  renderer.domElement.style.borderRadius = "var(--radius)";
  renderer.domElement.style.border = "1px solid var(--rule)";
  host.appendChild(renderer.domElement);

  S = {
    host, renderer, scene, camera,
    avatars: [], effects: [], raf: null, clock: 0, last: 0,
    orbit: { az: 0.9, el: 0.42, r: 9, drag: null, auto: true },
    match: null, lastMoveKey: "", shattered: {}, disposables: [],
    labelTex: new Map(), labelOwned: new Set(), fxLights: [],
    sizeW: w, sizeH: h, observer: null, onResize: null,
    /* three only logs a lost context and keeps accepting render() calls,
       so an unhandled loss left the tick loop presenting into a dead
       context forever. A lost context is routine on the web (GPU reset,
       too many live contexts); tear down to the host's 2D fallback
       instead of a black stage that never recovers. */
    onContextLost: () => { unmountArena3D(); }
  };
  renderer.domElement.addEventListener("webglcontextlost", S.onContextLost);

  /* The canvas element is CSS width:100%, so it already follows the host;
     the backing store, the camera aspect and the projection were measured
     once at mount and never after, which stretched the whole stage the
     moment the window narrowed or the phone was turned sideways. Watch the
     host and re-measure. */
  if (typeof ResizeObserver === "function") {
    S.observer = new ResizeObserver(() => { resize(); });
    S.observer.observe(host);
  } else if (window.addEventListener) {
    S.onResize = () => { resize(); };

    window.addEventListener("resize", S.onResize);
  }

  buildStage();
  bindPointer();
  applyTheme();

  return S;
}

/* Re-measure the host and re-derive everything that was sized from it. */
function resize() {
  if (!S) return;
  /* A zero-width host (hidden mid-transition) must keep the old targets:
     sizing the drawing buffer to 0 and the projection aspect to 0 froze
     a degenerate view in place. */
  if (!S.host.clientWidth) {
    return;
  }

  const w = Math.max(1, S.host.clientWidth);

  const h = Math.max(240, Math.round(w * 0.45)),
    pr = Math.min(window.devicePixelRatio || 1, 2);

  if (w === S.sizeW && h === S.sizeH) return;
  S.sizeW = w; S.sizeH = h;

  if (pr !== S.renderer.getPixelRatio()) {
    S.renderer.setPixelRatio(pr);
  }

  S.renderer.setSize(w, h);
  S.camera.aspect = w / h;
  S.camera.updateProjectionMatrix();

  if (reducedMotion.matches) { stepScene(0); S.renderer.render(S.scene, S.camera); }
}

function track(obj) { S.disposables.push(obj); return obj; }

function buildStage() {
  var floor = new THREE.Group();
  /*
   * The disc, its ring, and radial spokes: the 2D view's tiled ground as a
   * dais. Materials are re-tinted in applyTheme, not rebuilt.
   */
  var disc = new THREE.Mesh(
    track(new THREE.CylinderGeometry(4.4, 4.6, 0.22, 64)),
    track(new THREE.MeshStandardMaterial({ roughness: 0.85, metalness: 0.1 }))
  );

  disc.name = "disc";
  floor.add(disc);

  var ring = new THREE.Mesh(
    track(new THREE.TorusGeometry(4.5, 0.045, 12, 96)),
    track(new THREE.MeshBasicMaterial())
  );

  ring.rotation.x = Math.PI / 2;
  ring.position.y = 0.12;
  ring.name = "ring";
  S.ringMat = ring.material;
  floor.add(ring);
  var spokes = new THREE.Group();
  spokes.name = "spokes";
  var spokeGeo = track(new THREE.BoxGeometry(4.1, 0.012, 0.02));
  var spokeMat = track(new THREE.MeshBasicMaterial({ transparent: true, opacity: 0.25 }));

  for (var i = 0; i < 12; i++) {
    var sp = new THREE.Mesh(spokeGeo, spokeMat);
    sp.position.y = 0.115;
    sp.rotation.y = (i / 12) * Math.PI;
    spokes.add(sp);
  }

  floor.add(spokes);
  S.scene.add(floor);
  S.floor = floor;

  S.amb = new THREE.AmbientLight(0xffffff, 0.55);
  S.key = new THREE.DirectionalLight(0xffffff, 1.4);
  S.key.position.set(3, 7, 4);
  S.rim = new THREE.PointLight(0xffffff, 8, 30);
  S.rim.position.set(-5, 3, -5);
  S.scene.add(S.amb, S.key, S.rim);
}

function applyTheme() {
  if (!S) return;
  var p = pal();
  /* applyTheme runs on mount, every rebuild and every theme change, so the
     background colour and fog are kept and re-coloured: allocating a fresh
     Color and Fog per call uploaded nothing new but churned two GPU-bound
     objects a frame that changes only on a theme change needs once. */
  if (S.bgColor) {
    S.bgColor.set(p.bg);
  } else {
    S.bgColor = new THREE.Color(p.bg);
    S.scene.background = S.bgColor;
    S.fog = new THREE.Fog(S.bgColor, 10, 26);
    S.scene.fog = S.fog;
  }

  S.floor.getObjectByName("disc").material.color.set(p.rule);

  if (S.ringMat) S.ringMat.color.set(p.accent);

  if (S.haloMat) S.haloMat.color.set(p.ok);
  S.floor.getObjectByName("spokes").children.forEach(function (sp) { sp.material.color.set(p.fg); });
}

/* --------------------------------------------------------------- avatars */

function placeFor(i, n) {
  /*
   * Pairwise faces the two across the centre, like the 2D stage; a royale
   * spreads the circle.
   */
  var a = n <= 2 ? (i === 0 ? Math.PI : 0) : (i / n) * Math.PI * 2 - Math.PI / 2;
  var r = n <= 2 ? 2.6 : 3.1;

  return new THREE.Vector3(Math.cos(a) * r, 0.95, Math.sin(a) * r);
}

function buildAvatars(m) {
  /* Dispose the outgoing subtree: bodies, HP rings and label sprites were
     removed from the scene but never disposed, so every new match leaked
     their GPU buffers (the HP ring was untracked, labels untracked too). */
  S.avatars.forEach(function (a) {
    S.scene.remove(a.group);
    a.group.traverse(function (o) {
      if (o.geometry && !Object.values(sharedGeo).includes(o.geometry)) o.geometry.dispose();

      if (o.material && o.material !== S.haloMat) {
        /* Label textures are scene-cached and shared, so the traverse skips
           them: disposing here disposed a cached texture still handed to
           the next match's sprite, and clearing the cache per rebuild tore
           the sharing anyway. Ownership stays with the cache. The shared
           halo material likewise outlives one match's avatars. */
        if (o.material.map && !S.labelOwned.has(o.material.map)) o.material.map.dispose();
        o.material.dispose();
      }
    });
  });
  S.avatars = [];
  var cs = m.combatants || [];
  cs.forEach(function (c, i) {
    var color = colorFor(c.label || String(i));
    var group = new THREE.Group();

    var body = new THREE.Mesh(
      track(avatarGeometry(i)),
      track(new THREE.MeshStandardMaterial({
        color, roughness: 0.35, metalness: 0.25,
        emissive: color.clone().multiplyScalar(0.25)
      }))
    );

    body.name = "body";
    group.add(body);

    /*
     * HP arc: a flat ring sector on the floor under the avatar, rebuilt only
     * when hp changes (cheap: 1 small geometry).
     */
    var hpArc = new THREE.Mesh(hpGeometry(1), track(new THREE.MeshBasicMaterial({ side: THREE.DoubleSide })));
    hpArc.rotation.x = -Math.PI / 2;
    hpArc.position.y = -0.78;
    hpArc.name = "hp";
    group.add(hpArc);

    var label = labelSprite(c.label || `#${i + 1}`, pal().fg);
    label.name = "label";
    label.position.y = 1.15;
    group.add(label);

    group.position.copy(placeFor(i, cs.length));
    S.scene.add(group);
    S.avatars.push({ group, body, hp: hpArc, base: group.position.clone(), color: color.clone(), hpFrac: 1, out: false });
  });
}

function hpGeometry(frac) {
  /* frac is clamped here, at the geometry sink: a non-finite thetaLength
     uploads NaN vertices every later frame reads. */
  var f = Math.min(1, Math.max(0, Number.isFinite(frac) ? frac : 0));

  return new THREE.RingGeometry(0.62, 0.78, 40, 1, Math.PI / 2, Math.max(0.02, f) * Math.PI * 2);
}

function hpColorOf(frac, p) {
  return frac > 0.5 ? p.ok : (frac > 0.2 ? p.warn : p.danger);
}

/* ---------------------------------------------------------------- effects */

// A move effect is a closure advanced per-frame until it returns false.

/* Each added PointLight costs shader work on every lit surface, and three
   recompiles the scene's programs when the light count changes, so a burst
   of moves paid a recompile per light. Cap live effect lights and drop the
   trail light entirely: the bolt's emissive sphere already reads as the
   glow; a light that lights nothing at bolt size is pure cost. */
var MAX_FX_LIGHTS = 2;

function fxLight(color, intensity, distance) {
  if (S.fxLights.length >= MAX_FX_LIGHTS) return null;
  var l = new THREE.PointLight(color, intensity, distance);
  S.fxLights.push(l);

  return l;
}

function fxLightDone(l) {
  var i = S.fxLights.indexOf(l);

  if (i >= 0) S.fxLights.splice(i, 1);
}

function addFlash(at, color) {
  var light = fxLight(color, 30, 8);

  if (!light) return;
  light.position.copy(at);
  S.scene.add(light);
  var t0 = S.clock;
  S.effects.push(function () {
    var t = (S.clock - t0) / 0.35;

    if (t >= 1) { S.scene.remove(light); fxLightDone(light); return false; }

    light.intensity = 30 * (1 - t);

    return true;
  });
}

function addBolt(fromI, toI, color) {
  var a = S.avatars[fromI], b = S.avatars[toI];

  if (!a || !b) return;
  var mat = track(new THREE.MeshBasicMaterial({ color }));
  var bolt = new THREE.Mesh(effectGeo("bolt", function () { return new THREE.SphereGeometry(0.12, 12, 12); }), mat);
  S.scene.add(bolt);
  var t0 = S.clock;
  S.effects.push(function () {
    var t = (S.clock - t0) / 0.55;

    if (t >= 1) {
      S.scene.remove(bolt);
      addFlash(b.group.position, color);

      return false;
    }

    var p0 = a.group.position, p1 = b.group.position;
    bolt.position.lerpVectors(p0, p1, t);
    bolt.position.y += Math.sin(t * Math.PI) * 1.5; // the arc

    return true;
  });
}

function addShield(i, color) {
  var a = S.avatars[i];

  if (!a) return;

  var shell = new THREE.Mesh(
    effectGeo("shield", function () { return new THREE.SphereGeometry(0.9, 24, 16); }),
    track(new THREE.MeshBasicMaterial({ color, transparent: true, opacity: 0.35, side: THREE.DoubleSide }))
  );

  shell.position.copy(a.group.position);
  S.scene.add(shell);
  var t0 = S.clock;
  S.effects.push(function () {
    var t = (S.clock - t0) / 0.8;

    if (t >= 1) { S.scene.remove(shell); return false; }

    shell.scale.setScalar(1 + t * 0.35);
    shell.material.opacity = 0.35 * (1 - t);

    return true;
  });
}

function addPillar(i, color) {
  var a = S.avatars[i];

  if (!a) return;

  var beam = new THREE.Mesh(
    effectGeo("pillar", function () { return new THREE.CylinderGeometry(0.5, 0.7, 9, 24, 1, true); }),
    track(new THREE.MeshBasicMaterial({ color, transparent: true, opacity: 0.3, side: THREE.DoubleSide }))
  );

  beam.position.copy(a.group.position);
  beam.position.y = 4.4;
  S.scene.add(beam);
  var t0 = S.clock;
  S.effects.push(function () {
    var t = (S.clock - t0) / 1.4;

    if (t >= 1) { S.scene.remove(beam); return false; }

    beam.material.opacity = 0.3 * (1 - t);
    beam.rotation.y = t * 2;

    return true;
  });
}

/*
 * Elimination: the avatar shatters into its own vertices, and the shards
 * spiral into the centre and down — the compactor as a vortex.
 */
function addShatter(i) {
  var a = S.avatars[i];

  if (!a || a.shattered) return;
  a.shattered = true;
  a.body.visible = false;
  var color = a.color.clone();
  var count = 90;
  var geo = track(new THREE.BufferGeometry());
  var pos = new Float32Array(count * 3);
  var seed = [];

  for (var k = 0; k < count; k++) {
    var v = new THREE.Vector3().randomDirection().multiplyScalar(0.4 + Math.random() * 0.3).add(a.group.position);
    pos[k * 3] = v.x; pos[k * 3 + 1] = v.y; pos[k * 3 + 2] = v.z;
    seed.push({ p: v, ang: Math.atan2(v.z, v.x), r: Math.hypot(v.x, v.z), y: v.y, spin: 1.5 + Math.random() * 2 });
  }

  geo.setAttribute("position", new THREE.BufferAttribute(pos, 3));
  var pts = new THREE.Points(geo, new THREE.PointsMaterial({ color, size: 0.07, transparent: true }));
  S.scene.add(pts);
  var t0 = S.clock;
  S.effects.push(function () {
    var t = (S.clock - t0) / 2.6;

    if (t >= 1) {
      S.scene.remove(pts);
      /* The shatter's own geometry/material were tracked for unmount, but
         never disposed when the effect ended: dispose at the end, and drop
         the now-dead entries so unmount does not dispose them a second
         time. (Effect materials elsewhere are likewise tracked; this one
         is per-elimination, the leak that grew with every match.) */
      if (pts.material?.dispose) {
        pts.material.dispose();
      }

      if (pts.geometry?.dispose) {
        pts.geometry.dispose();
      }

      S.disposables = S.disposables.filter(function (d) {
        return d !== pts.material && d !== pts.geometry;
      });

      return false;
    }

    var arr = pts.geometry.attributes.position.array;

    for (var k2 = 0; k2 < seed.length; k2++) {
      var s = seed[k2];
      var r = s.r * (1 - t);
      var ang = s.ang + s.spin * t * 3;
      arr[k2 * 3] = Math.cos(ang) * r;
      arr[k2 * 3 + 1] = s.y * (1 - t) - t * 1.2;
      arr[k2 * 3 + 2] = Math.sin(ang) * r;
    }

    pts.geometry.attributes.position.needsUpdate = true;
    pts.material.opacity = 1 - t * 0.7;

    return true;
  });
}

function addCrown(i) {
  var a = S.avatars[i];

  if (!a || a.crowned) return;
  a.crowned = true;
  var p = pal();
  /* One halo material for the scene's life, re-coloured by applyTheme: a
     crown per winner used to mint (and track) a fresh material each time,
     and the traverse in buildAvatars disposed it a second time. */
  if (S.haloMat) {
    S.haloMat.color.set(p.ok);
  } else {
    S.haloMat = track(new THREE.MeshBasicMaterial({ color: p.ok }));
  }

  var halo = new THREE.Mesh(
    effectGeo("halo", function () { return new THREE.TorusGeometry(0.5, 0.035, 10, 48); }),
    S.haloMat
  );

  halo.rotation.x = Math.PI / 2;
  halo.position.y = 0.95;
  halo.name = "halo";
  a.group.add(halo);
}

/* ------------------------------------------------------------- frame loop */

function startLoop() {
  if (S.raf) return;
  S.last = performance.now();
  S.raf = window.requestAnimationFrame(tick);
}

function stopLoop() {
  if (S?.raf) { window.cancelAnimationFrame(S.raf); S.raf = null; }
}

function tick(now) {
  if (!S) return;
  S.raf = null;
  // Same no-background-timer rule as the 2D canvas: a hidden view stops.
  var view = document.getElementById("view-arena");

  if (!document.body.contains(S.renderer.domElement) || view?.hidden) return;
  var dt = Math.min(0.05, (now - S.last) / 1000);
  S.last = now;
  S.clock += dt;
  stepScene(dt);
  S.renderer.render(S.scene, S.camera);
  S.raf = window.requestAnimationFrame(tick);
}

function stepScene(dt) {
  var t = S.clock;

  if (S.orbit.auto && dt > 0) S.orbit.az += dt * 0.12;
  var o = S.orbit;
  S.camera.position.set(
    Math.cos(o.az) * Math.cos(o.el) * o.r,
    Math.sin(o.el) * o.r,
    Math.sin(o.az) * Math.cos(o.el) * o.r
  );
  S.camera.lookAt(0, 0.6, 0);

  S.avatars.forEach(function (a, i) {
    var gone = a.out;
    var bob = gone ? 0 : Math.sin(t * 1.5 + i * 1.1) * 0.08;
    a.group.position.y = a.base.y + bob + (a.sink ?? 0);

    if (!gone) {
      a.body.rotation.y += dt * (0.4 + i * 0.07);
      a.body.rotation.x = Math.sin(t * 0.7 + i) * 0.12;
    } else if (S.match && S.match.combatants[i] && S.match.combatants[i].conceded && !S.match.combatants[i].eliminated) {
      // A concession sinks to half-height and dims, but stays on stage.
      a.sink = Math.max(-0.5, (a.sink || 0) - dt * 0.3);
      a.body.material.transparent = true;
      a.body.material.opacity = Math.max(0.35, a.body.material.opacity - dt * 0.5);
    }

    var halo = a.group.getObjectByName("halo");

    if (halo) { halo.rotation.z += dt * 1.2; halo.position.y = 0.95 + Math.sin(t * 2) * 0.05; }
  });

  S.effects = S.effects.filter(function (fx) { return fx(); });
}

/* ------------------------------------------------------------------ update */

// Called by arena.js on every renderMatch while 3D is active. Diffs the
// match into scene changes; the frame loop only animates what this queued.
export function updateArena3D(m) {
  if (!S || !m) return;

  var rebuild = !S.match || (S.match.id !== m.id) ||
    ((S.match.combatants || []).length !== (m.combatants || []).length);

  S.match = m;

  if (rebuild) {
    S.lastMoveKey = "";
    buildAvatars(m);
    applyTheme();
  }

  var p = pal();
  (m.combatants || []).forEach(function (c, i) {
    var a = S.avatars[i];

    if (!a) return;
    var frac = c.max_hp > 0 ? c.hp / c.max_hp : 0;

    if (!Number.isFinite(frac)) frac = 0;
    frac = Math.min(1, Math.max(0, frac));

    if (frac !== a.hpFrac) {
      a.hpFrac = frac;
      a.hp.geometry.dispose();
      a.hp.geometry = hpGeometry(frac);
    }

    a.hp.material.color.set(hpColorOf(frac, p));
    var gone = c.eliminated || c.conceded;

    if (gone && !a.out) {
      a.out = true;

      if (c.eliminated && !reducedMotion.matches) addShatter(i);
    }

    a.body.material.opacity = 1;

    if (m.verdict && m.verdict.winner === i) addCrown(i);
  });

  /*
   * Play the newest move exactly once, keyed the same way the 2D view keys
   * its pose clock.
   */
  var last = lastMove(m);
  var key = last ? (last.round + ":" + last.combatant + ":" + last.move) : "";

  if (last && key !== S.lastMoveKey) {
    S.lastMoveKey = key;

    if (!reducedMotion.matches) {
      var actor = last.combatant;
      var target = typeof last.target === "number" ? last.target : (actor === 0 ? 1 : 0);
      var color = (S.avatars[actor] ? S.avatars[actor].color : new THREE.Color(pal().accent)).clone();
      color.multiplyScalar(1.3);

      if (last.move === "attack" || last.move === "counter") addBolt(actor, target, color);
      else if (last.move === "block") addShield(actor, color);
      else if (last.move === "final_stand") { addPillar(actor, color); addBolt(actor, target, color); }
    }
  }

  if (reducedMotion.matches) {
    stopLoop();
    stepScene(0);
    S.renderer.render(S.scene, S.camera);

    return;
  }

  startLoop();
}

/* ---------------------------------------------------------------- pointer */

function bindPointer() {
  var el = S.renderer.domElement;
  el.style.touchAction = "none";
  /* #arena-stage carries pointer-events-none: it is a decorative overlay over
     the transcript, so the 2D canvas under it must stay uninteractive. This
     host inherits that, and without putting the events back here every handler
     below -- drag to orbit, wheel to zoom -- was dead: the 3D stage could only
     be watched auto-orbiting, never turned. */
  el.style.pointerEvents = "auto";
  el.addEventListener("pointerdown", function (e) {
    S.orbit.drag = { x: e.clientX, y: e.clientY, az: S.orbit.az, el: S.orbit.el };
    S.orbit.auto = false;
    el.setPointerCapture(e.pointerId);
  });
  el.addEventListener("pointermove", function (e) {
    var d = S && S.orbit.drag;

    if (!d) return;
    S.orbit.az = d.az + (e.clientX - d.x) * 0.008;
    S.orbit.el = Math.max(0.12, Math.min(1.2, d.el + (e.clientY - d.y) * 0.006));

    if (reducedMotion.matches) { stepScene(0); S.renderer.render(S.scene, S.camera); }
  });
  el.addEventListener("pointerup", function () {
    if (S) { S.orbit.drag = null; S.orbit.auto = true; }
  });
  el.addEventListener("wheel", function (e) {
    e.preventDefault();
    S.orbit.r = Math.max(5, Math.min(16, S.orbit.r + e.deltaY * 0.01));

    if (reducedMotion.matches) { stepScene(0); S.renderer.render(S.scene, S.camera); }
  }, { passive: false });
}

/* ---------------------------------------------------------------- theming */

export function retheme() {
  if (!S) {
    return;
  }

  applyTheme();
  /* Label textures are keyed by the fg colour they were rasterised in, so a
     theme change stale-dates every cached one: rebuild each label sprite
     (the avatar's text does not change, only its colour) and drop the old
     cache entries, disposing a texture only once no sprite references it. */
  const p = pal(), stale = [...S.labelOwned];

  S.labelTex.clear();
  S.labelOwned.clear();

  for (const t of stale) {
    t.dispose();
  }

  for (let i = 0; i < S.avatars.length; i += 1) {
    const a = S.avatars[i], c = S.match?.combatants?.[i], label = a.group.getObjectByName("label");

    a.hp.material.color.set(hpColorOf(a.hpFrac, p));

    if (!label || !c) {
      continue;
    }

    const fresh = labelSprite(c.label || `#${i + 1}`, p.fg);

    fresh.position.copy(label.position);
    a.group.remove(label);

    if (label.material) {
      label.material.dispose();
    }

    a.group.add(fresh);
  }

  if (reducedMotion.matches) { stepScene(0); S.renderer.render(S.scene, S.camera); }
}

/* ---------------------------------------------------------------- unmount */

export function unmountArena3D() {
  if (!S) return;
  stopLoop();

  if (S.observer) { S.observer.disconnect(); S.observer = null; }

  if (S.onResize) { window.removeEventListener("resize", S.onResize); S.onResize = null; }

  if (S.onContextLost) {
    S.renderer.domElement.removeEventListener("webglcontextlost", S.onContextLost);
    S.onContextLost = null;
  }
  /*
   * Dispose GPU resources, not just the DOM node: a toggled-off stage must
   * not keep buffers alive for a view nobody is looking at.
   */
  S.disposables.forEach(function (d) { if (d && d.dispose) d.dispose(); });
  S.labelTex.forEach(function (t) { t.dispose(); });
  S.renderer.dispose();

  if (S.renderer.domElement.parentNode) S.renderer.domElement.parentNode.removeChild(S.renderer.domElement);
  S = null;
}

