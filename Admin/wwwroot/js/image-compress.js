// QPS - compress and resize images in the browser before they are uploaded. No library: header parsing + canvas.
//
// How it is used: the module installs one "change" listener (capture phase) on the document. When the user picks
// files in ANY <input type="file"> (MudFileUpload / InputFile render one), JPG and PNG images are replaced by smaller
// versions BEFORE Blazor sees the files: rotated upright, resized to the longest-side limit, re-encoded (JPEG for
// photos, PNG when transparent), which also drops EXIF / GPS metadata. Other files are passed through unchanged.
// The server still checks every file (Infrastructure/Services/V1/ImageCompressor.cs), so a browser that cannot do
// this simply uploads the original.
//
// Settings come from <meta name="qps-image-compression" content='{"maxEdge":1600,"quality":0.8,"maxMegapixels":40}'>
// (rendered by App.razor from appsettings "ImageCompression"). An input can opt out with data-qps-compress="off".

export const DEFAULTS = Object.freeze({
    maxEdge: 1600,        // longest side in pixels after compression
    quality: 0.8,         // JPEG quality 0..1
    maxMegapixels: 40,    // larger images are not decoded in the browser (the server refuses them with a message)
    minGain: 0.1,         // a clean original is kept unless the new file is at least 10% smaller
});

const HEADER_BYTES = 1024 * 1024;   // enough for SOF / IHDR after large EXIF and ICC blocks

// ---------------------------------------------------------------------------------------------------------------
// Header reading (no decoding)
// ---------------------------------------------------------------------------------------------------------------

/**
 * Reads format, size, EXIF orientation and metadata presence from the first bytes of a JPEG or PNG.
 * @param {Uint8Array} b
 * @returns {{format: 'jpeg'|'png'|null, width: number, height: number, orientation: number, hasMetadata: boolean, mayHaveAlpha: boolean}}
 */
export function readImageHeader(b) {
    const none = { format: null, width: 0, height: 0, orientation: 1, hasMetadata: false, mayHaveAlpha: false };
    if (!b || b.length < 8) return none;
    if (b[0] === 0xFF && b[1] === 0xD8) return readJpeg(b) ?? none;
    if (b[0] === 0x89 && b[1] === 0x50 && b[2] === 0x4E && b[3] === 0x47 && b[4] === 0x0D && b[5] === 0x0A && b[6] === 0x1A && b[7] === 0x0A)
        return readPng(b) ?? none;
    return none;
}

function readJpeg(b) {
    const r = { format: 'jpeg', width: 0, height: 0, orientation: 1, hasMetadata: false, mayHaveAlpha: false };
    let i = 2;
    while (i + 4 <= b.length) {
        if (b[i] !== 0xFF) return null;                          // corrupt
        const marker = b[i + 1];
        if (marker === 0xFF) { i++; continue; }                   // fill byte
        if (marker === 0xD8 || marker === 0x01 || (marker >= 0xD0 && marker <= 0xD7)) { i += 2; continue; }
        if (marker === 0xD9 || marker === 0xDA) break;           // end / start of scan
        const len = (b[i + 2] << 8) | b[i + 3];
        if (len < 2) return null;
        const seg = i + 4;
        if (marker === 0xE1) {                                    // APP1: EXIF or XMP
            r.hasMetadata = true;
            if (b[seg] === 0x45 && b[seg + 1] === 0x78 && b[seg + 2] === 0x69 && b[seg + 3] === 0x66 && b[seg + 4] === 0 && b[seg + 5] === 0)
                r.orientation = exifOrientation(b, seg + 6, Math.min(b.length, seg + len - 2));
        } else if (marker === 0xED) {                             // APP13: IPTC
            r.hasMetadata = true;
        } else if (marker >= 0xC0 && marker <= 0xCF && marker !== 0xC4 && marker !== 0xC8 && marker !== 0xCC) {
            if (seg + 5 > b.length) return null;                  // SOFn: precision, height, width
            r.height = (b[seg + 1] << 8) | b[seg + 2];
            r.width = (b[seg + 3] << 8) | b[seg + 4];
            return r.width > 0 && r.height > 0 ? r : null;
        }
        i += 2 + len;
    }
    return null;                                                  // no frame header found
}

/** Orientation tag (0x0112) of the TIFF block that starts at t; 1 when missing or unreadable. */
function exifOrientation(b, t, end) {
    if (t + 8 > end) return 1;
    const le = b[t] === 0x49 && b[t + 1] === 0x49;               // "II" little endian, "MM" big endian
    if (!le && !(b[t] === 0x4D && b[t + 1] === 0x4D)) return 1;
    const u16 = (o) => le ? b[o] | (b[o + 1] << 8) : (b[o] << 8) | b[o + 1];
    const u32 = (o) => le ? (b[o] | (b[o + 1] << 8) | (b[o + 2] << 16) | (b[o + 3] << 24)) >>> 0
                          : ((b[o] << 24) | (b[o + 1] << 16) | (b[o + 2] << 8) | b[o + 3]) >>> 0;
    const ifd = t + u32(t + 4);
    if (ifd + 2 > end) return 1;
    const count = u16(ifd);
    for (let k = 0; k < count; k++) {
        const e = ifd + 2 + k * 12;
        if (e + 12 > end) return 1;
        if (u16(e) === 0x0112) {
            const v = u16(e + 8);
            return v >= 1 && v <= 8 ? v : 1;
        }
    }
    return 1;
}

function readPng(b) {
    const r = { format: 'png', width: 0, height: 0, orientation: 1, hasMetadata: false, mayHaveAlpha: false };
    const u32 = (o) => ((b[o] << 24) | (b[o + 1] << 16) | (b[o + 2] << 8) | b[o + 3]) >>> 0;
    const type = (o) => String.fromCharCode(b[o], b[o + 1], b[o + 2], b[o + 3]);
    if (b.length < 33 || type(12) !== 'IHDR') return null;
    r.width = u32(16);
    r.height = u32(20);
    const colorType = b[25];
    r.mayHaveAlpha = colorType === 4 || colorType === 6;          // grey+alpha, RGBA
    let i = 8;
    while (i + 8 <= b.length) {
        const len = u32(i), t = type(i + 4);
        if (t === 'tRNS') r.mayHaveAlpha = true;                  // palette / colour-key transparency
        if (t === 'eXIf' || t === 'tEXt' || t === 'zTXt' || t === 'iTXt') r.hasMetadata = true;
        if (t === 'eXIf') r.orientation = exifOrientation(b, i + 8, Math.min(b.length, i + 8 + len));
        if (t === 'IDAT' || t === 'IEND') break;
        i += 12 + len;
    }
    return r.width > 0 && r.height > 0 ? r : null;
}

// ---------------------------------------------------------------------------------------------------------------
// Compression
// ---------------------------------------------------------------------------------------------------------------

const IMAGE_EXT = /\.(jpe?g|png)$/i;

/** True when the file looks like a JPG / PNG by name or type (the header decides for sure). */
export function isCandidate(file) {
    return !!file && (IMAGE_EXT.test(file.name || '') || /^image\/(jpeg|png)$/i.test(file.type || ''));
}

let orientationProbe = null;

/** Does createImageBitmap apply the EXIF orientation itself? (all current browsers do; checked once) */
export function browserAppliesOrientation() {
    orientationProbe ??= (async () => {
        try {
            const c = document.createElement('canvas');
            c.width = 2; c.height = 1;
            const blob = await new Promise((res) => c.toBlob(res, 'image/jpeg', 0.9));
            const jpeg = withExifOrientation(new Uint8Array(await blob.arrayBuffer()), 6);   // 6 = rotate 90°: 2x1 becomes 1x2
            const bmp = await createImageBitmap(new Blob([jpeg], { type: 'image/jpeg' }));
            const applied = bmp.width === 1 && bmp.height === 2;
            bmp.close?.();
            return applied;
        } catch {
            return true;
        }
    })();
    return orientationProbe;
}

/**
 * Compresses one image file. Never throws: when something cannot be done the original file is returned.
 * @param {File} file
 * @param {Partial<typeof DEFAULTS> & {forceManualOrientation?: boolean}} [options]
 * @returns {Promise<{file: File, changed: boolean, reason: string, width?: number, height?: number}>}
 */
export async function compressImage(file, options = {}) {
    const o = { ...DEFAULTS, ...options };
    const keep = (reason) => ({ file, changed: false, reason });
    if (!isCandidate(file)) return keep('not-an-image');

    let head;
    try {
        head = readImageHeader(new Uint8Array(await file.slice(0, HEADER_BYTES).arrayBuffer()));
    } catch {
        return keep('unreadable');
    }
    if (!head.format) return keep('not-jpg-or-png');                                   // the server rejects it with a message
    if (head.width * head.height > o.maxMegapixels * 1e6) return keep('too-many-pixels'); // never decode a decompression bomb

    // Normally the browser's decoder applies the EXIF rotation. If it does not (or a test forces it), the EXIF block
    // is removed before decoding, so the pixels arrive exactly as stored and our own transform turns them upright.
    const manual = head.orientation > 1 && head.format === 'jpeg' && (o.forceManualOrientation || !(await browserAppliesOrientation()));

    let bitmap;
    try {
        bitmap = manual
            ? await createImageBitmap(new Blob([withoutJpegExif(new Uint8Array(await file.arrayBuffer()))], { type: 'image/jpeg' }))
            : await createImageBitmap(file);
    } catch {
        return keep('decode-failed');
    }

    try {
        const swap = manual && head.orientation >= 5;
        const srcW = swap ? bitmap.height : bitmap.width;        // size as it should be shown
        const srcH = swap ? bitmap.width : bitmap.height;
        const scale = Math.min(1, o.maxEdge / Math.max(srcW, srcH));
        const w = Math.max(1, Math.round(srcW * scale));
        const h = Math.max(1, Math.round(srcH * scale));

        const canvas = drawScaled(bitmap, w, h, manual ? head.orientation : 1);
        const transparent = head.mayHaveAlpha && hasTransparency(canvas);
        const type = transparent ? 'image/png' : 'image/jpeg';
        const blob = await toBlob(canvas, type, o.quality);
        if (!blob) return keep('encode-failed');

        const resized = scale < 1;
        const rotated = head.orientation > 1;
        const sameFormat = transparent ? head.format === 'png' : head.format === 'jpeg';
        if (sameFormat && !resized && !rotated && !head.hasMetadata && blob.size > file.size * (1 - o.minGain))
            return { ...keep('no-gain'), width: w, height: h };

        const name = renameFor(file.name, transparent ? 'png' : 'jpeg');
        return {
            file: new File([blob], name, { type, lastModified: file.lastModified }),
            changed: true, reason: 'compressed', width: w, height: h,
        };
    } catch {
        return keep('failed');
    } finally {
        bitmap.close?.();
    }
}

/** Draws the bitmap at w x h (orientation 1..8 = EXIF), halving in steps for big reductions so the result stays sharp. */
function drawScaled(bitmap, w, h, orientation) {
    let src = bitmap, sw = bitmap.width, sh = bitmap.height;
    const swap = orientation >= 5;
    const targetW = swap ? h : w, targetH = swap ? w : h;           // size before rotation
    while (sw / 2 >= targetW && sh / 2 >= targetH) {               // step down by halves
        const step = makeCanvas(Math.round(sw / 2), Math.round(sh / 2));
        const sctx = step.getContext('2d');
        sctx.imageSmoothingEnabled = true;
        sctx.imageSmoothingQuality = 'high';
        sctx.drawImage(src, 0, 0, step.width, step.height);
        src = step; sw = step.width; sh = step.height;
    }
    const out = makeCanvas(w, h);
    const ctx = out.getContext('2d');
    ctx.imageSmoothingEnabled = true;
    ctx.imageSmoothingQuality = 'high';
    // EXIF orientations: transform so the stored pixels are drawn the way they should be shown
    switch (orientation) {
        case 2: ctx.setTransform(-1, 0, 0, 1, w, 0); break;
        case 3: ctx.setTransform(-1, 0, 0, -1, w, h); break;
        case 4: ctx.setTransform(1, 0, 0, -1, 0, h); break;
        case 5: ctx.setTransform(0, 1, 1, 0, 0, 0); break;
        case 6: ctx.setTransform(0, 1, -1, 0, w, 0); break;
        case 7: ctx.setTransform(0, -1, -1, 0, w, h); break;
        case 8: ctx.setTransform(0, -1, 1, 0, 0, h); break;
        default: break;
    }
    ctx.drawImage(src, 0, 0, targetW, targetH);
    return out;
}

function makeCanvas(w, h) {
    if (typeof OffscreenCanvas !== 'undefined') return new OffscreenCanvas(w, h);
    const c = document.createElement('canvas');
    c.width = w; c.height = h;
    return c;
}

function hasTransparency(canvas) {
    const d = canvas.getContext('2d').getImageData(0, 0, canvas.width, canvas.height).data;
    for (let i = 3; i < d.length; i += 4) if (d[i] !== 255) return true;
    return false;
}

function toBlob(canvas, type, quality) {
    if (typeof canvas.convertToBlob === 'function') return canvas.convertToBlob({ type, quality });
    return new Promise((res) => canvas.toBlob(res, type, quality));
}

/** Keeps the name when the extension already fits the output format, otherwise replaces it. */
export function renameFor(name, format) {
    const ext = (name.match(/\.[^.]*$/) || [''])[0].toLowerCase();
    const fits = format === 'png' ? ext === '.png' : ext === '.jpg' || ext === '.jpeg';
    if (fits) return name;
    const base = ext ? name.slice(0, -ext.length) : name;
    return base + (format === 'png' ? '.png' : '.jpg');
}

/** The JPEG without its APP1 (EXIF / XMP) segments; everything else is copied unchanged. */
export function withoutJpegExif(b) {
    const parts = [b.subarray(0, 2)];
    let i = 2;
    while (i + 4 <= b.length && b[i] === 0xFF) {
        const marker = b[i + 1];
        if (marker === 0xDA || marker === 0xD9) break;          // image data follows: copy the rest as is
        const len = (b[i + 2] << 8) | b[i + 3];
        if (marker !== 0xE1) parts.push(b.subarray(i, i + 2 + len));
        i += 2 + len;
    }
    parts.push(b.subarray(i));
    const out = new Uint8Array(parts.reduce((n, p) => n + p.length, 0));
    let o = 0;
    for (const p of parts) { out.set(p, o); o += p.length; }
    return out;
}

/** Returns the JPEG with an APP1 EXIF block holding only an Orientation tag (used by the orientation probe). */
export function withExifOrientation(jpeg, orientation) {
    const tiff = [0x49, 0x49, 0x2A, 0x00, 0x08, 0x00, 0x00, 0x00, 0x01, 0x00,
                  0x12, 0x01, 0x03, 0x00, 0x01, 0x00, 0x00, 0x00, orientation & 0xFF, 0x00, 0x00, 0x00,
                  0x00, 0x00, 0x00, 0x00];
    const len = 2 + 6 + tiff.length;
    const app1 = [0xFF, 0xE1, len >> 8, len & 0xFF, 0x45, 0x78, 0x69, 0x66, 0x00, 0x00, ...tiff];
    const out = new Uint8Array(jpeg.length + app1.length);
    out.set(jpeg.subarray(0, 2), 0);
    out.set(app1, 2);
    out.set(jpeg.subarray(2), 2 + app1.length);
    return out;
}

// ---------------------------------------------------------------------------------------------------------------
// File input interception
// ---------------------------------------------------------------------------------------------------------------

const ourEvents = new WeakSet();

/**
 * Listens for file selections under root (capture phase, so it runs before Blazor's listener on the input),
 * replaces images by compressed versions and then re-sends the change event to Blazor.
 * @returns {() => void} function that removes the listener
 */
export function install(root = document, options = {}) {
    const handler = (e) => onChange(e, options);
    root.addEventListener('change', handler, true);
    return () => root.removeEventListener('change', handler, true);
}

async function onChange(e, options) {
    const input = e.target;
    if (ourEvents.has(e)) return;                                           // our own re-sent event
    if (!input || input.tagName !== 'INPUT' || input.type !== 'file') return;
    if (input.dataset?.qpsCompress === 'off') return;
    const files = Array.from(input.files || []);
    if (!files.some(isCandidate)) return;                                   // nothing to do: Blazor handles it as usual
    if (typeof DataTransfer === 'undefined') return;                        // very old browser: upload originals

    e.stopImmediatePropagation();                                           // Blazor gets the event after compression
    const busy = showBusy(files.filter(isCandidate).length);
    const result = [];
    try {
        let done = 0;
        for (const f of files) {
            if (isCandidate(f)) {
                const r = await compressImage(f, options);
                result.push(r.file);
                busy.update(++done);
            } else {
                result.push(f);
            }
        }
        const dt = new DataTransfer();
        result.forEach((f) => dt.items.add(f));
        input.files = dt.files;
    } catch {
        // keep whatever the input holds (the originals); the server compresses them
    } finally {
        busy.close();
    }
    const again = new Event('change', { bubbles: true });
    ourEvents.add(again);
    input.dispatchEvent(again);
}

function showBusy(total) {
    if (typeof document === 'undefined' || total < 1) return { update() {}, close() {} };
    const el = document.createElement('div');
    el.setAttribute('role', 'status');
    el.className = 'qps-image-busy';
    el.style.cssText = 'position:fixed;inset:auto 16px 16px auto;z-index:20000;padding:10px 14px;border-radius:6px;' +
                       'background:rgba(33,33,33,.9);color:#fff;font:14px system-ui,sans-serif;box-shadow:0 2px 8px rgba(0,0,0,.3)';
    const text = (n) => `Preparing images ${n} / ${total}…`;
    el.textContent = text(0);
    document.body.appendChild(el);
    return { update: (n) => { el.textContent = text(n); }, close: () => el.remove() };
}

function readConfig() {
    try {
        const meta = document.querySelector('meta[name="qps-image-compression"]');
        return meta ? JSON.parse(meta.content) : {};
    } catch {
        return {};
    }
}

// Install once for the whole app (a second import of the module does not install a second listener).
if (typeof document !== 'undefined' && !globalThis.__qpsImageCompressInstalled) {
    globalThis.__qpsImageCompressInstalled = true;
    install(document, readConfig());
}
