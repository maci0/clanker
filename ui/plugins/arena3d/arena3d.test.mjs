import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { dirname, join } from "node:path";
import { strict as assert } from "node:assert";
import { test } from "node:test";

// Source-pinned, like the other plugin suites here: the module imports three
// and /webui/*, so it cannot be loaded in node.
const here = dirname(fileURLToPath(import.meta.url));
const js = readFileSync(join(here, "app.js"), "utf8");

test("the 3D stage re-measures when its host resizes", () => {
  // The canvas element is CSS width:100%, so the *element* followed the host
  // while the backing store, the camera aspect and the projection stayed
  // frozen at mount. Narrowing the window or turning a phone sideways
  // stretched the whole stage, with nothing on screen to say so. The host is
  // now watched, and the teardown releases the watch.
  assert.match(js, /new ResizeObserver\(/);
  assert.match(js, /camera\.aspect = w \/ h/);
  assert.match(js, /camera\.updateProjectionMatrix\(\)/);
  assert.match(js, /S\.observer\.disconnect\(\)/);

  const from = js.indexOf("function resize()");
  const to = js.indexOf("function track(");
  assert.ok(from >= 0 && to > from, "resize() is still there");
  const body = js.slice(from, to);
  assert.match(body, /renderer\.setSize\(w, h\)/, "the backing store follows too");
  assert.match(body, /if \(!S\) return;/, "a resize after unmount is a no-op, not a throw");
});

test("the 3D stage is reachable by the pointer", () => {
  // #arena-stage is a decorative overlay with pointer-events-none, so the 2D
  // canvas under it must stay uninteractive -- but this host inherits it, and
  // nothing put the events back, so every handler bindPointer() attaches (drag
  // to orbit, wheel to zoom, the grab cursor) was dead: the stage could only be
  // watched auto-orbiting, never turned.
  const from = js.indexOf("function bindPointer()");
  const body = js.slice(from, js.indexOf("/* ---------------------------------------------------------------- theming */", from));
  assert.match(body, /pointerEvents = "auto"/,
    "the interactive stage re-enables its own pointer events");
  assert.match(body, /addEventListener\("pointerdown"/);
  assert.match(body, /addEventListener\("wheel"/);
});

test("the stage unmounts without a live observer", () => {
  const from = js.indexOf("export function unmountArena3D(");
  const body = js.slice(from, js.indexOf("S = null;", from));
  assert.match(body, /if \(S\.observer\) \{ S\.observer\.disconnect\(\); S\.observer = null; \}/);
  assert.match(body, /if \(S\.onResize\) \{ window\.removeEventListener\("resize", S\.onResize\)/);
});

test("move effects reuse one shared geometry instead of allocating per effect", () => {
  assert.match(js, /function effectGeo\(/);
  for (const name of ["bolt", "shield", "pillar", "halo"]) {
    assert.match(js, new RegExp('effectGeo\\("' + name + '"'), name + " shares its geometry");
  }
  assert.equal((js.match(/new THREE\.SphereGeometry\(0\.12/g) || []).length, 1, "bolt geometry built once");
  assert.equal((js.match(/new THREE\.SphereGeometry\(0\.9, 24, 16\)/g) || []).length, 1, "shield geometry built once");
});

test("effect point lights are capped and the bolt carries no trail light", () => {
  assert.match(js, /MAX_FX_LIGHTS = 2/);
  assert.match(js, /function fxLight\(/);
  assert.doesNotMatch(js, /PointLight\(color, 12, 6\)/, "the per-bolt trail light is gone");
});

test("avatar rebuilds dispose the outgoing subtree and its label textures", () => {
  const from = js.indexOf("function buildAvatars(m)");
  const body = js.slice(from, js.indexOf("function hpGeometry", from));
  assert.match(body, /o\.geometry\.dispose\(\)/);
  assert.match(body, /o\.material\.dispose\(\)/);
  assert.match(body, /o\.material\.map\.dispose\(\)/);
});

test("the renderer asks for a low-power GPU and no preserved buffer", () => {
  assert.match(js, /powerPreference: "low-power"/);
  assert.match(js, /preserveDrawingBuffer: false/); // low-power, no readback
});

test("the stage records which GPU answered, once at mount, and never times it", () => {
  // powerPreference is a hint the browser may ignore, and a GPU-time claim
  // holds for one GPU/driver/clock only: without the device that actually
  // answered, a later timing of this stage cannot be keyed to a baseline.
  // The key is read once at mount (the debug extension where available,
  // masked otherwise) and logged once; it must not enter the frame loop
  // or be read as a cost, and no timer query may appear.
  const mount = js.indexOf("function gpuKeyOf(gl)");
  const body = js.slice(mount, js.indexOf("function mountStage(", mount));
  assert.match(body, /WEBGL_debug_renderer_info/);
  assert.match(body, /UNMASKED_RENDERER_WEBGL/);
  assert.match(body, /\(unknown\)/, "a masked renderer is recorded as unknown, not invented");
  // The key names the driver version and the clock admission beside the
  // device: VERSION is the only browser-visible driver string, and a
  // result stored without it compares across driver updates. WebGL
  // exposes no clock at all, so the level is recorded as unpinned rather
  // than left absent for a reader to assume pinned.
  assert.match(body, /gl\.VERSION/, "the driver version is part of the key");
  assert.match(body, /clock: "unpinned"/, "the clock level is recorded, not assumed");

  const stage = js.slice(js.indexOf("function mountStage("), js.indexOf("function resize()", js.indexOf("function mountStage(")));
  assert.match(stage, /gpuKeyOf\(renderer\.getContext\(\)\)/, "the key is read from the context that answered");
  assert.match(stage, /console\.info\("\[arena3d\] gpu key vendor=" /, "the key is logged once at mount");
  assert.match(stage, /" version=" \+ gpu\.version/, "the version is logged with the key");
  assert.match(stage, /" clock=" \+ gpu\.clock/, "the clock admission is logged with the key");

  const tickBody = js.slice(js.indexOf("function tick("), js.indexOf("function stepScene("));
  assert.doesNotMatch(tickBody, /gpuKeyOf|getParameter|getContext\(\)/, "never per frame");
  assert.doesNotMatch(js, /EXT_disjoint_timer_query|timerQuery|beginQuery\(|endQuery\(/, "no GPU timer query claims a time here");
});

test("a lost WebGL context unmounts the stage instead of rendering into it forever", () => {
  // three only logs "Context Lost" and sets its internal flag; it keeps
  // accepting render() calls, so without this the tick loop burns rAFs
  // presenting a dead context (and on the web a lost context is routine:
  // GPU reset, too many live contexts). The stage must tear down to the
  // 2D fallback the host already owns, and not render after the loss.
  const mount = js.indexOf("export function mountArena3D(");
  const body = js.slice(mount, js.indexOf("/* Re-measure the host", mount));
  assert.match(body, /addEventListener\("webglcontextlost"/);
  assert.match(body, /unmountArena3D\(\)/);
  const unmountBody = js.slice(js.indexOf("export function unmountArena3D("));
  assert.match(unmountBody, /removeEventListener\("webglcontextlost"/);

  const tickBody = js.slice(js.indexOf("function tick("), js.indexOf("function stepScene("));
  assert.match(tickBody, /if \(!S\) return;/, "a tick queued before the loss is a no-op");
});

test("zero-size resizes and non-finite HP cannot reach the renderer", () => {
  // A zero-width host (display:none mid-transition) used to size the
  // drawing buffer 0x240 and the projection aspect to 0, freezing that
  // degenerate view in place: the next real size compare saw equal
  // w/h against a same-sized collapse and never rebuilt.
  const resizeBody = js.slice(js.indexOf("function resize()"), js.indexOf("function track("));
  assert.match(resizeBody, /Math\.max\(1, /);
  assert.match(resizeBody, /if \(w === S\.sizeW && h === S\.sizeH\) return;/);

  // hp/max_hp is model-supplied JSON: NaN or a negative max turned the
  // frac into NaN/Infinity, and RingGeometry(thetaLength=NaN) uploads
  // NaN vertices into the float target for every later pass to read.
  assert.doesNotMatch(js, /c\.max_hp \? Math\.max\(0, c\.hp \/ c\.max_hp\) : 0/);
  assert.match(js, /Number\.isFinite\(frac\)/);
});

test("the background colour and fog are allocated once, not per retheme", () => {
  // applyTheme runs on mount, every avatar rebuild and every theme change.
  // Minting a fresh THREE.Color (the scene background) and THREE.Fog per
  // call churned two GPU-bound objects whose only values move on a theme
  // change; the kept pair is recoloured instead.
  assert.equal((js.match(/new THREE\.Fog\(/g) || []).length, 1, "one fog for the scene life");
  assert.match(js, /S\.bgColor = new THREE\.Color\(p\.bg\)/);
  assert.match(js, /S\.bgColor\.set\(p\.bg\)/);
  assert.match(js, /S\.scene\.fog = S\.fog/);
});

test("cached label textures are owned by the cache and rekeyed on retheme", () => {
  // The rebuild traverse used to dispose every sprite map and then clear
  // the cache, so a texture shared by name was disposed while the next
  // match still handed it out, and the sharing it paid for was torn per
  // rebuild. Ownership now sits with the cache (labelOwned); the traverse
  // skips owned maps, and a retheme -- which changes the fg colour the
  // labels were rasterised in -- drops the stale cache and rebuilds the
  // sprites instead of leaving them in the old theme colour.
  assert.match(js, /labelOwned: new Set\(\)/);
  assert.match(js, /S\.labelOwned\.add\(tex\)/);
  assert.match(js, /!S\.labelOwned\.has\(o\.material\.map\)/, "traverse skips cache-owned maps");

  const build = js.slice(js.indexOf("function buildAvatars(m)"), js.indexOf("function hpGeometry", js.indexOf("function buildAvatars(m)")));
  assert.doesNotMatch(build, /S\.labelTex\.clear\(\)/, "a rebuild keeps the shared label cache");

  const retheme = js.slice(js.indexOf("export function retheme()"));
  assert.match(retheme, /S\.labelTex\.clear\(\)/, "a retheme drops the stale-colour cache");
  assert.match(retheme, /getObjectByName\("label"\)/, "labels are found by name to rebuild them");
  assert.match(retheme, /t\.dispose\(\)/, "stale textures are disposed once dropped");
});

test("an ended shatter disposes its geometry and material instead of leaking per elimination", () => {
  // The Points were removed from the scene when the effect ended, but the
  // per-elimination BufferGeometry and its PointsMaterial were only ever
  // disposed at unmount -- tracked, so unmount disposed them all over again.
  const shatter = js.slice(js.indexOf("function addShatter(i)"), js.indexOf("function addCrown(i)", js.indexOf("function addShatter(i)")));
  assert.match(shatter, /pts\.material\.dispose\(\)/);
  assert.match(shatter, /pts\.geometry\.dispose\(\)/);
  assert.match(shatter, /S\.disposables = S\.disposables\.filter\(/, "dead entries leave the unmount list");
  assert.doesNotMatch(shatter, /track\(new THREE\.PointsMaterial/, "the material is not tracked for unmount");
});

test("one halo material serves every crown and is recoloured on retheme", () => {
  // Each crown used to mint a tracked MeshBasicMaterial, and the rebuild
  // traverse disposed it a second time (the shared geometry check had no
  // material twin). The halo material is scene-lived now: created once,
  // skipped by the traverse, recoloured by applyTheme.
  const crown = js.slice(js.indexOf("function addCrown(i)"), js.indexOf("update", js.indexOf("function addCrown(i)")));
  assert.match(crown, /S\.haloMat = track\(new THREE\.MeshBasicMaterial/);
  assert.match(crown, /S\.haloMat\n/, "the halo mesh reuses the shared material");
  assert.equal((crown.match(/track\(new THREE\.MeshBasicMaterial/g) || []).length, 1, "one halo material, created once");

  const build = js.slice(js.indexOf("function buildAvatars(m)"), js.indexOf("function hpGeometry", js.indexOf("function buildAvatars(m)")));
  assert.match(build, /o\.material !== S\.haloMat/, "the traverse leaves the shared halo material alone");

  const theme = js.slice(js.indexOf("function applyTheme()"), js.indexOf("avatars", js.indexOf("function applyTheme()")));
  assert.match(theme, /S\.haloMat\.color\.set\(p\.ok\)/);
});
