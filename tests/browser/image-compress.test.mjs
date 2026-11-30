// Runs the browser tests for Admin/wwwroot/js/image-compress.js in a real Chromium (Playwright).
//   node tests/browser/image-compress.test.mjs
// Exit code 0 = all passed. Needs Node 18+ and the "playwright" package with Chromium installed.
import http from 'node:http';
import { readFile } from 'node:fs/promises';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { createRequire } from 'node:module';

const require = createRequire(import.meta.url);
const { chromium } = require('playwright');

const here = path.dirname(fileURLToPath(import.meta.url));
const wwwroot = path.resolve(here, '../../Admin/wwwroot');
const types = { '.html': 'text/html', '.js': 'text/javascript', '.mjs': 'text/javascript' };

// /js/... from the portal's wwwroot, /test/... from this folder
const server = http.createServer(async (req, res) => {
    const url = new URL(req.url, 'http://localhost');
    const file = url.pathname.startsWith('/test/')
        ? path.join(here, url.pathname.slice('/test/'.length))
        : path.join(wwwroot, url.pathname);
    if (!file.startsWith(here) && !file.startsWith(wwwroot)) { res.writeHead(403).end(); return; }
    try {
        const body = await readFile(file);
        res.writeHead(200, { 'Content-Type': types[path.extname(file)] ?? 'application/octet-stream' }).end(body);
    } catch {
        res.writeHead(404).end();
    }
});
await new Promise((r) => server.listen(0, '127.0.0.1', r));
const base = `http://127.0.0.1:${server.address().port}`;

const browser = await chromium.launch();
const page = await browser.newPage();
const errors = [];
page.on('pageerror', (e) => errors.push(String(e)));

let passed = 0, failed = 0;
async function run(name, fn) {
    const t0 = Date.now();
    try {
        await fn();
        passed++;
        console.log(`  PASS  ${name} (${Date.now() - t0} ms)`);
    } catch (e) {
        failed++;
        console.log(`  FAIL  ${name}\n        ${String(e.message ?? e).split('\n').join('\n        ')}`);
    }
}
const assert = (cond, msg) => { if (!cond) throw new Error(msg); };

async function freshPage() {
    await page.goto(`${base}/test/harness.html`);
    await page.waitForFunction(() => window.ready === true);
}

try {
    await freshPage();

    // 1. unit tests that run inside the browser
    const names = await page.evaluate(() => Object.keys(window.T.allTests()));
    console.log(`image-compress.js - ${names.length} browser tests`);
    for (const name of names)
        await run(name, () => page.evaluate((n) => window.T.allTests()[n](), name));

    // 2. the real flow: user picks files -> our listener compresses -> the input's own listener (Blazor) gets them once
    console.log('file input interception');
    const big = Buffer.from(await page.evaluate(async () => window.T.toBase64(await window.T.jpeg(4000, 3000))), 'base64');
    const exifPhoto = Buffer.from(await page.evaluate(async () => window.T.toBase64(window.T.withExif(await window.T.jpeg(3000, 4000), 1))), 'base64');
    const pdf = Buffer.from('%PDF-1.4 test document');

    await run('picked images are compressed before the upload component sees them, other files untouched', async () => {
        await freshPage();
        await page.setInputFiles('#f', [
            { name: 'site.jpg', mimeType: 'image/jpeg', buffer: big },
            { name: 'doc.pdf', mimeType: 'application/pdf', buffer: pdf },
            { name: 'phone.jpg', mimeType: 'image/jpeg', buffer: exifPhoto },
        ]);
        await page.waitForFunction(() => window.received.f.length > 0, null, { timeout: 30000 });
        await page.waitForTimeout(300);                                    // a second (unwanted) notification would arrive here
        const got = await page.evaluate(() => window.received.f);
        assert(got.length === 1, `the upload component must be notified exactly once, got ${got.length}`);
        const [site, doc, phone] = got[0];
        assert(site.name === 'site.jpg' && site.type === 'image/jpeg' && site.size < big.length / 3, `site.jpg: ${JSON.stringify(site)} (was ${big.length})`);
        assert(doc.name === 'doc.pdf' && doc.size === pdf.length, `doc.pdf must be untouched: ${JSON.stringify(doc)}`);
        assert(phone.size < exifPhoto.length, `phone.jpg must be smaller: ${phone.size} vs ${exifPhoto.length}`);
        const meta = await page.evaluate(async () => {
            const f = document.getElementById('f').files[2];
            return window.mod.readImageHeader(new Uint8Array(await f.arrayBuffer()));
        });
        assert(meta.width === 1200 && meta.height === 1600 && !meta.hasMetadata, `phone.jpg header: ${JSON.stringify(meta)}`);
        assert(await page.locator('.qps-image-busy').count() === 0, 'progress note must be removed');
    });

    await run('an input marked data-qps-compress="off" gets the original file', async () => {
        await freshPage();
        await page.setInputFiles('#off', [{ name: 'site.jpg', mimeType: 'image/jpeg', buffer: big }]);
        await page.waitForFunction(() => window.received.off.length > 0);
        const got = await page.evaluate(() => window.received.off[0][0]);
        assert(got.size === big.length, `original expected, got ${got.size} vs ${big.length}`);
    });

    await run('a selection with no images is not delayed or changed', async () => {
        await freshPage();
        await page.setInputFiles('#f', [{ name: 'doc.pdf', mimeType: 'application/pdf', buffer: pdf }]);
        await page.waitForFunction(() => window.received.f.length > 0);
        const got = await page.evaluate(() => window.received.f);
        assert(got.length === 1 && got[0][0].size === pdf.length, JSON.stringify(got));
    });

    await run('no script errors on the page', async () => {
        assert(errors.length === 0, errors.join('\n'));
    });
} finally {
    await browser.close();
    server.close();
}

console.log(`\n${passed} passed, ${failed} failed`);
process.exit(failed === 0 ? 0 : 1);
