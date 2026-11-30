// Browser-side tests for Admin/wwwroot/js/image-compress.js. Run by image-compress.test.mjs in Chromium.
// Every exported function whose name starts with "test" is a test: it throws on failure.
import { readImageHeader, compressImage, renameFor, browserAppliesOrientation, isCandidate } from '/js/image-compress.js';

// ---------- test images ----------

/** Photo-like pixels (gradient + noise) so JPEG / PNG sizes behave like a real photo. */
function photoCanvas(w, h) {
    const c = new OffscreenCanvas(w, h);
    const ctx = c.getContext('2d');
    const img = ctx.createImageData(w, h);
    let seed = 1;
    const rnd = () => ((seed = (seed * 1103515245 + 12345) & 0x7fffffff) / 0x7fffffff);
    for (let y = 0, i = 0; y < h; y++)
        for (let x = 0; x < w; x++, i += 4) {
            img.data[i] = Math.min(255, Math.max(0, (x * 255) / w + (rnd() * 40 - 20)));
            img.data[i + 1] = Math.min(255, Math.max(0, (y * 255) / h + (rnd() * 40 - 20)));
            img.data[i + 2] = 90 + rnd() * 70;
            img.data[i + 3] = 255;
        }
    ctx.putImageData(img, 0, 0);
    return c;
}

async function bytesOf(canvas, type, quality) {
    const blob = await canvas.convertToBlob({ type, quality });
    return new Uint8Array(await blob.arrayBuffer());
}

export const jpeg = (w, h, q = 0.92) => bytesOf(photoCanvas(w, h), 'image/jpeg', q);
export const png = (w, h) => bytesOf(photoCanvas(w, h), 'image/png');

/** Left half red, right half blue (to check that rotation moves pixels). */
async function halvesJpeg(w, h) {
    const c = new OffscreenCanvas(w, h), ctx = c.getContext('2d');
    ctx.fillStyle = '#0000ff'; ctx.fillRect(0, 0, w, h);
    ctx.fillStyle = '#ff0000'; ctx.fillRect(0, 0, w / 2, h);
    return bytesOf(c, 'image/jpeg', 1);
}

async function transparentPng(w, h) {
    const c = new OffscreenCanvas(w, h), ctx = c.getContext('2d');
    ctx.clearRect(0, 0, w, h);
    ctx.fillStyle = '#ff0000'; ctx.fillRect(0, 0, w / 2, h / 2);
    return bytesOf(c, 'image/png');
}

/** APP1 EXIF block with camera model, orientation and GPS latitude, inserted after SOI (same layout as the C# tests). */
export function withExif(jpg, orientation) {
    const t = [];
    const u16 = (v) => t.push(v & 0xFF, (v >> 8) & 0xFF);
    const u32 = (v) => { u16(v & 0xFFFF); u16((v >>> 16) & 0xFFFF); };
    const entry = (tag, type, count, value) => { u16(tag); u16(type); u32(count); u32(value); };
    t.push(0x49, 0x49); u16(42); u32(8);
    u16(3); entry(0x0110, 2, 7, 50); entry(0x0112, 3, 1, orientation); entry(0x8825, 4, 1, 58); u32(0);
    for (const ch of 'PhoneX\0') t.push(ch.charCodeAt(0));
    t.push(0);
    u16(2); entry(0x0001, 2, 2, 'N'.charCodeAt(0)); entry(0x0002, 5, 3, 88); u32(0);
    for (const [n, d] of [[19, 1], [4, 1], [0, 1]]) { u32(n); u32(d); }
    const len = 2 + 6 + t.length;
    const app1 = [0xFF, 0xE1, len >> 8, len & 0xFF, 0x45, 0x78, 0x69, 0x66, 0, 0, ...t];
    const out = new Uint8Array(jpg.length + app1.length);
    out.set(jpg.subarray(0, 2)); out.set(app1, 2); out.set(jpg.subarray(2), 2 + app1.length);
    return out;
}

/** A PNG that only claims to be huge (header, no pixel data) - what a decompression bomb looks like before decoding. */
function pngHeaderOnly(w, h) {
    const b = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13, 0x49, 0x48, 0x44, 0x52];
    const be = (v) => b.push((v >>> 24) & 255, (v >>> 16) & 255, (v >>> 8) & 255, v & 255);
    be(w); be(h); b.push(8, 6, 0, 0, 0, 0, 0, 0, 0);
    return new Uint8Array(b);
}

const file = (bytes, name, type) => new File([bytes], name, { type });

/** Base64 of a byte array, in chunks (one big String.fromCharCode call overflows the stack). */
export function toBase64(b) {
    let s = '';
    for (let i = 0; i < b.length; i += 0x8000) s += String.fromCharCode(...b.subarray(i, i + 0x8000));
    return btoa(s);
}
const headOf = async (f) => readImageHeader(new Uint8Array(await f.arrayBuffer()));

async function pixel(f, x, y) {
    const bmp = await createImageBitmap(f);
    const c = new OffscreenCanvas(bmp.width, bmp.height), ctx = c.getContext('2d');
    ctx.drawImage(bmp, 0, 0);
    const d = ctx.getImageData(x, y, 1, 1).data;
    return { r: d[0], g: d[1], b: d[2], a: d[3] };
}

function eq(actual, expected, what) {
    const a = JSON.stringify(actual), e = JSON.stringify(expected);
    if (a !== e) throw new Error(`${what}: expected ${e}, got ${a}`);
}
function ok(cond, what) { if (!cond) throw new Error(what); }

// ---------- header reading ----------

export async function testHeaderOfJpegWithExif() {
    const h = readImageHeader(withExif(await jpeg(64, 48), 6));
    eq([h.format, h.width, h.height, h.orientation, h.hasMetadata], ['jpeg', 64, 48, 6, true], 'jpeg header');
}

export async function testHeaderOfCleanJpegAndPng() {
    const j = readImageHeader(await jpeg(30, 20));
    eq([j.format, j.width, j.height, j.orientation, j.hasMetadata], ['jpeg', 30, 20, 1, false], 'clean jpeg');
    const p = readImageHeader(await png(30, 20));
    eq([p.format, p.width, p.height, p.hasMetadata, p.mayHaveAlpha], ['png', 30, 20, false, true], 'png');
}

export async function testHeaderOfGarbageAndTruncatedFiles() {
    eq(readImageHeader(new TextEncoder().encode('hello, I am text')).format, null, 'text');
    eq(readImageHeader(new Uint8Array([0xFF, 0xD8, 0xFF])).format, null, 'truncated jpeg');
    eq(readImageHeader(new Uint8Array(0)).format, null, 'empty');
    const jpg = await jpeg(10, 10);
    eq(readImageHeader(jpg.subarray(0, 20)).format, null, 'jpeg cut before the frame header');
}

// ---------- compression ----------

export async function testLargePhotoIsResizedToTheLongestSideAndStaysJpeg() {
    const src = file(await jpeg(4000, 3000), 'site.jpg', 'image/jpeg');
    const r = await compressImage(src);
    eq([r.changed, r.file.name, r.file.type], [true, 'site.jpg', 'image/jpeg'], 'result');
    const h = await headOf(r.file);
    eq([h.width, h.height], [1600, 1200], 'size');
    ok(r.file.size < src.size / 3, `size ${r.file.size} vs ${src.size}`);
}

export async function testTallImageIsLimitedByItsHeight() {
    const r = await compressImage(file(await jpeg(1000, 6000), 'scan.jpg', 'image/jpeg'));
    const h = await headOf(r.file);
    eq([h.width, h.height], [267, 1600], 'size');
}

export async function testSmallCleanJpegIsKeptAsItIs() {
    const src = file(await jpeg(900, 600, 0.6), 'ok.jpeg', 'image/jpeg');
    const r = await compressImage(src);
    eq([r.changed, r.reason], [false, 'no-gain'], 'kept');
    ok(r.file === src, 'same File object');
}

export async function testSmallImageIsNeverEnlarged() {
    const r = await compressImage(file(withExif(await jpeg(800, 600), 1), 'small.jpg', 'image/jpeg'));
    const h = await headOf(r.file);
    eq([r.changed, h.width, h.height], [true, 800, 600], 'not enlarged');
}

export async function testPngPhotoBecomesAMuchSmallerJpeg() {
    const src = file(await png(2400, 1600), 'photo.PNG', 'image/png');
    const r = await compressImage(src);
    eq([r.file.name, r.file.type, (await headOf(r.file)).format], ['photo.jpg', 'image/jpeg', 'jpeg'], 'jpeg');
    ok(r.file.size * 5 < src.size, `size ${r.file.size} vs ${src.size}`);
}

export async function testTransparentImageStaysPngEvenWhenNamedJpg() {
    const r = await compressImage(file(await transparentPng(2000, 1000), 'logo.jpg', 'image/jpeg'));
    eq([r.file.name, r.file.type], ['logo.png', 'image/png'], 'png');
    eq((await pixel(r.file, 1500, 700)).a, 0, 'transparent area');
    eq((await pixel(r.file, 100, 100)).a, 255, 'opaque area');
}

export async function testExifAndGpsAreRemoved() {
    const src = file(withExif(await jpeg(2000, 1500), 1), 'factory.jpg', 'image/jpeg');
    ok((await headOf(src)).hasMetadata, 'source has metadata');
    const r = await compressImage(src);
    eq((await headOf(r.file)).hasMetadata, false, 'output metadata');
    const text = new TextDecoder('latin1').decode(new Uint8Array(await r.file.arrayBuffer()));
    ok(!text.includes('PhoneX'), 'camera model must be gone');
}

// orientation 6 / 8 / 3, once applied by the browser's decoder and once drawn by our own transform code
const orientationTests = {};
for (const [o, w, h] of [[6, 1200, 1600], [8, 1200, 1600], [3, 1600, 1200]]) {
    for (const manual of [false, true]) {
        orientationTests[`testOrientation${o}${manual ? 'DrawnByOurCode' : 'AppliedByBrowser'}`] = async () => {
            const r = await compressImage(file(withExif(await jpeg(4000, 3000), o), 'p.jpg', 'image/jpeg'), { forceManualOrientation: manual });
            const head = await headOf(r.file);
            eq([head.width, head.height, head.orientation, head.hasMetadata], [w, h, 1, false], `orientation ${o}`);
        };
    }
}

export async function testRotationMovesThePixelsNotJustTheSize() {
    for (const manual of [false, true]) {
        // 40x20: left red, right blue. EXIF 6 = rotate 90° clockwise → top red, bottom blue.
        const r = await compressImage(file(withExif(await halvesJpeg(40, 20), 6), 'r.jpg', 'image/jpeg'), { forceManualOrientation: manual });
        const head = await headOf(r.file);
        eq([head.width, head.height], [20, 40], `size (manual=${manual})`);
        const top = await pixel(r.file, 10, 5), bottom = await pixel(r.file, 10, 35);
        ok(top.r > 200 && top.b < 60, `top should be red (manual=${manual}): ${JSON.stringify(top)}`);
        ok(bottom.b > 200 && bottom.r < 60, `bottom should be blue (manual=${manual}): ${JSON.stringify(bottom)}`);
    }
}

export async function testDecompressionBombIsNotDecoded() {
    const src = file(pngHeaderOnly(16000, 16000), 'bomb.png', 'image/png');
    const t0 = performance.now();
    const r = await compressImage(src);
    eq([r.changed, r.reason], [false, 'too-many-pixels'], 'bomb');
    ok(performance.now() - t0 < 500, 'must not try to decode');
}

export async function testNonImagesAndBrokenImagesArePassedThrough() {
    const pdf = file(new TextEncoder().encode('%PDF-1.4 test'), 'doc.pdf', 'application/pdf');
    eq((await compressImage(pdf)).reason, 'not-an-image', 'pdf');
    const fake = file(new TextEncoder().encode('not really a jpeg'), 'fake.jpg', 'image/jpeg');
    const r = await compressImage(fake);
    eq([r.changed, r.reason], [false, 'not-jpg-or-png'], 'fake jpg');
    ok(r.file === fake, 'fake jpg unchanged');
}

export async function testSettingsAreUsed() {
    const r = await compressImage(file(await jpeg(3000, 2000), 'a.jpg', 'image/jpeg'), { maxEdge: 800 });
    const h = await headOf(r.file);
    eq([h.width, h.height], [800, 533], 'maxEdge');
}

export async function testRenameAndCandidates() {
    eq(renameFor('photo.PNG', 'jpeg'), 'photo.jpg', 'png->jpg');
    eq(renameFor('a.jpeg', 'jpeg'), 'a.jpeg', 'jpeg kept');
    eq(renameFor('logo.jpg', 'png'), 'logo.png', 'jpg->png');
    eq(renameFor('noext', 'jpeg'), 'noext.jpg', 'no extension');
    eq([isCandidate(new File([], 'a.JPG')), isCandidate(new File([], 'a.pdf')), isCandidate(new File([], 'x', { type: 'image/png' }))],
       [true, false, true], 'candidates');
}

export async function testExifCanBeRemovedWithoutTouchingTheImage() {
    const { withoutJpegExif } = await import('/js/image-compress.js');
    const clean = await jpeg(64, 48);
    const stripped = withoutJpegExif(withExif(clean, 6));
    eq(Array.from(stripped), Array.from(clean), 'stripped bytes equal the original');
}

export async function testBrowserAppliesOrientationIsDetected() {
    eq(typeof (await browserAppliesOrientation()), 'boolean', 'probe');
}

/** All tests, including the generated orientation ones. */
export function allTests() {
    const out = {};
    for (const [k, v] of Object.entries(exportsForRunner)) if (k.startsWith('test')) out[k] = v;
    return { ...out, ...orientationTests };
}

const exportsForRunner = {
    testHeaderOfJpegWithExif, testHeaderOfCleanJpegAndPng, testHeaderOfGarbageAndTruncatedFiles,
    testLargePhotoIsResizedToTheLongestSideAndStaysJpeg, testTallImageIsLimitedByItsHeight, testSmallCleanJpegIsKeptAsItIs,
    testSmallImageIsNeverEnlarged, testPngPhotoBecomesAMuchSmallerJpeg, testTransparentImageStaysPngEvenWhenNamedJpg,
    testExifAndGpsAreRemoved, testRotationMovesThePixelsNotJustTheSize, testDecompressionBombIsNotDecoded,
    testNonImagesAndBrokenImagesArePassedThrough, testSettingsAreUsed, testRenameAndCandidates, testBrowserAppliesOrientationIsDetected,
    testExifCanBeRemovedWithoutTouchingTheImage,
};
