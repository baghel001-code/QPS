# Browser tests: image compression before upload

`Admin/wwwroot/js/image-compress.js` (our own code, no library) compresses JPG / PNG files in the browser before
any upload. It is loaded once in `Admin/Components/App.razor` and listens for file selections in every
`<input type="file">` (MudFileUpload and InputFile render one), so all upload screens use it without changes.

For each picked image it:

1. reads the header only (format, size, EXIF orientation, metadata) and does not decode images over
   `MaxMegapixels` (the server refuses those with a message);
2. decodes, turns the image upright (EXIF orientation), resizes to `MaxEdge` on the longest side (never enlarges);
3. re-encodes: JPEG for photos, PNG when the image has transparency; this also drops EXIF / GPS / camera data;
4. keeps a clean original if the new file would not be at least 10% smaller;
5. hands the smaller files to Blazor, which uploads them. Other files (PDF, Word) are passed through unchanged.

Settings come from appsettings `ImageCompression` (rendered into a `<meta name="qps-image-compression">` tag), the
same values the server-side check (`Infrastructure/Services/V1/ImageCompressor.cs`, SkiaSharp) uses. An input can
opt out with `data-qps-compress="off"`.

## Run

```bash
node tests/browser/image-compress.test.mjs
```

Needs Node.js 18+ and the `playwright` package with Chromium (`npx playwright install chromium`). The same run is
part of `dotnet test` (`BrowserImageCompressionTests`) and is skipped there, with the reason, when Node, Playwright
or Chromium is missing.

| File | What it is |
|---|---|
| `image-compress.test.mjs` | Runner: serves `Admin/wwwroot` and this folder, opens Chromium, runs the browser tests, then the real file-selection flow with `setInputFiles` |
| `image-compress.tests.js` | The browser-side tests and the generated test images (photos, transparent PNG, EXIF with orientation and GPS, fake oversized PNG) |
| `harness.html` | Test page with two file inputs and a listener on each, like Blazor's InputFile |
