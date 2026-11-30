using Application.Interfaces.V1;
using Domain.Entities.AppSettings;
using Microsoft.Extensions.Options;
using SkiaSharp;

namespace Infrastructure.Services.V1
{
    /// <summary>
    /// Server-side safety net for uploaded images (the portal already compresses images in the browser, see
    /// Admin/wwwroot/js/image-compress.js). Uses SkiaSharp (MIT licence).
    /// Order: read the header only → refuse too many pixels → decode (already scaled down for JPEG) → apply EXIF
    /// rotation → resize by the longest side → JPEG for photos, PNG when transparent (Skia writes no EXIF / GPS) →
    /// keep the original when re-encoding would not gain at least <see cref="MinGain"/>. Register as a singleton.
    /// </summary>
    public sealed class ImageCompressor : IImageCompressor
    {
        /// <summary>Re-encoded output must be at least 10% smaller, otherwise a clean original is kept (no double JPEG compression).</summary>
        private const double MinGain = 0.10;

        private static readonly HashSet<string> Compressible = new(StringComparer.OrdinalIgnoreCase) { ".jpg", ".jpeg", ".png" };

        private readonly ImageCompressionOptions _opt;
        private readonly SemaphoreSlim _gate;

        public ImageCompressor(IOptions<ImageCompressionOptions>? options = null)
        {
            _opt = options?.Value ?? new ImageCompressionOptions();
            _gate = new SemaphoreSlim(Math.Max(1, _opt.MaxConcurrent));
        }

        public bool IsCompressible(string fileName) => Compressible.Contains(Path.GetExtension(fileName ?? string.Empty));

        public async Task<ImageCompressionResult> CompressAsync(Stream input, string fileName, int? maxEdge = null, int? jpegQuality = null,
                                                                CancellationToken ct = default)
        {
            int edge = Math.Max(16, maxEdge ?? _opt.MaxEdge);
            int quality = Math.Clamp(jpegQuality ?? _opt.JpegQuality, 1, 100);

            byte[] original = await ReadAllAsync(input, ct);
            var probe = Probe(original, fileName);
            if (probe.Error is not null) return ImageCompressionResult.Fail(fileName, probe.Error);

            await _gate.WaitAsync(ct);
            try
            {
                using var codec = SKCodec.Create(new SKMemoryStream(original));
                int longest = Math.Max(codec.Info.Width, codec.Info.Height);
                bool needsResize = longest > edge;
                bool rotated = codec.EncodedOrigin is not (SKEncodedOrigin.TopLeft or SKEncodedOrigin.Default);
                bool hasMetadata = ImageMetadataScanner.HasMetadata(original);

                using var decoded = Decode(codec, needsResize ? edge : 0);
                if (decoded is null) return ImageCompressionResult.Fail(fileName, $"'{fileName}' could not be read as an image.");

                using var upright = Orient(decoded, codec.EncodedOrigin);
                using var sized = ResizeToEdge(upright, edge);
                var final = sized ?? upright;

                bool transparent = MayHaveAlpha(codec) && HasTransparency(final);
                byte[] output = transparent ? EncodePng(final) : EncodeJpeg(final, quality);

                bool sameFormat = transparent ? codec.EncodedFormat == SKEncodedImageFormat.Png : codec.EncodedFormat == SKEncodedImageFormat.Jpeg;
                if (sameFormat && !needsResize && !rotated && !hasMetadata && output.Length > original.Length * (1 - MinGain))
                    return new ImageCompressionResult(true, original, NameFor(fileName, codec.EncodedFormat), MimeOf(codec.EncodedFormat));

                return new ImageCompressionResult(true, output, WithExtension(fileName, transparent ? ".png" : ".jpg"),
                                                  transparent ? "image/png" : "image/jpeg");
            }
            finally
            {
                _gate.Release();
            }
        }

        public async Task<ImageCompressionResult> CompressSignatureAsync(Stream input, string fileName, int targetBytes, CancellationToken ct = default)
        {
            byte[] original = await ReadAllAsync(input, ct);
            var probe = Probe(original, fileName);
            if (probe.Error is not null) return ImageCompressionResult.Fail(fileName, probe.Error);

            await _gate.WaitAsync(ct);
            try
            {
                using var codec = SKCodec.Create(new SKMemoryStream(original));
                using var decoded = Decode(codec, 0);
                if (decoded is null) return ImageCompressionResult.Fail(fileName, $"'{fileName}' could not be read as an image.");
                using var upright = Orient(decoded, codec.EncodedOrigin);

                byte[]? smallest = null;
                for (int width = 350; width >= 150; width -= 50)          // narrower until it fits the target
                {
                    using var copy = upright.Width > width ? Resize(upright, width, Math.Max(1, (int)Math.Round(upright.Height * (double)width / upright.Width))) : null;
                    var bytes = EncodePng(copy ?? upright, grayIfPossible: true);
                    if (smallest is null || bytes.Length < smallest.Length) smallest = bytes;
                    if (bytes.Length <= targetBytes) break;
                }

                string? warning = smallest!.Length > targetBytes
                    ? $"The signature is {smallest.Length / 1024.0:0.0} KB; the {targetBytes / 1024.0:0.#} KB target could not be reached."
                    : null;
                return new ImageCompressionResult(true, smallest, WithExtension(fileName, ".png"), "image/png", Warning: warning);
            }
            finally
            {
                _gate.Release();
            }
        }

        // ---------- checks before decoding ----------

        private (string? Error, SKImageInfo Info) Probe(byte[] data, string fileName)
        {
            if (data.Length == 0) return ($"'{fileName}' is empty.", default);
            using var codec = SKCodec.Create(new SKMemoryStream(data));                  // header only, no pixels
            if (codec is null || codec.EncodedFormat is not (SKEncodedImageFormat.Jpeg or SKEncodedImageFormat.Png
                                                            or SKEncodedImageFormat.Webp or SKEncodedImageFormat.Bmp or SKEncodedImageFormat.Gif))
                return ($"'{fileName}' is not a valid JPG or PNG image.", default);

            long pixels = (long)codec.Info.Width * codec.Info.Height;
            if (pixels > (long)_opt.MaxMegapixels * 1_000_000)
                return ($"'{fileName}' is too large ({codec.Info.Width} x {codec.Info.Height} pixels). The limit is {_opt.MaxMegapixels} megapixels.", codec.Info);
            return (null, codec.Info);
        }

        // ---------- decode / orient / resize / encode ----------

        /// <summary>Decodes all pixels; when <paramref name="edge"/> &gt; 0, JPEGs are decoded at the smallest 1/8 step still ≥ edge.</summary>
        private static SKBitmap? Decode(SKCodec codec, int edge)
        {
            var size = codec.Info.Size;
            if (edge > 0)
            {
                float desired = (float)edge / Math.Max(size.Width, size.Height);
                var scaled = codec.GetScaledDimensions(desired);
                if (Math.Max(scaled.Width, scaled.Height) >= edge) size = scaled;
            }
            var info = new SKImageInfo(size.Width, size.Height, SKColorType.Rgba8888, SKAlphaType.Premul);
            var bitmap = new SKBitmap(info);
            var result = codec.GetPixels(info, bitmap.GetPixels());
            if (result is SKCodecResult.Success or SKCodecResult.IncompleteInput) return bitmap;
            bitmap.Dispose();
            return null;
        }

        /// <summary>Draws the pixels the way the EXIF orientation says they should be shown (1 = as stored).</summary>
        private static SKBitmap Orient(SKBitmap src, SKEncodedOrigin origin)
        {
            if (origin is SKEncodedOrigin.TopLeft or SKEncodedOrigin.Default) return src.Copy();
            int w = src.Width, h = src.Height;
            bool swap = origin is SKEncodedOrigin.LeftTop or SKEncodedOrigin.RightTop or SKEncodedOrigin.RightBottom or SKEncodedOrigin.LeftBottom;
            // x' = ScaleX*x + SkewX*y + TransX ; y' = SkewY*x + ScaleY*y + TransY
            SKMatrix m = origin switch
            {
                SKEncodedOrigin.TopRight    => new SKMatrix(-1, 0, w, 0, 1, 0, 0, 0, 1),    // mirror horizontally
                SKEncodedOrigin.BottomRight => new SKMatrix(-1, 0, w, 0, -1, h, 0, 0, 1),   // rotate 180
                SKEncodedOrigin.BottomLeft  => new SKMatrix(1, 0, 0, 0, -1, h, 0, 0, 1),    // mirror vertically
                SKEncodedOrigin.LeftTop     => new SKMatrix(0, 1, 0, 1, 0, 0, 0, 0, 1),     // transpose
                SKEncodedOrigin.RightTop    => new SKMatrix(0, -1, h, 1, 0, 0, 0, 0, 1),    // rotate 90 clockwise
                SKEncodedOrigin.RightBottom => new SKMatrix(0, -1, h, -1, 0, w, 0, 0, 1),   // transverse
                SKEncodedOrigin.LeftBottom  => new SKMatrix(0, 1, 0, -1, 0, w, 0, 0, 1),    // rotate 90 anticlockwise
                _ => SKMatrix.Identity,
            };
            var dst = new SKBitmap(new SKImageInfo(swap ? h : w, swap ? w : h, src.ColorType, src.AlphaType));
            using var canvas = new SKCanvas(dst);
            canvas.Clear(SKColors.Transparent);
            canvas.SetMatrix(m);
            canvas.DrawBitmap(src, 0, 0);
            return dst;
        }

        /// <summary>Null when the image already fits; never enlarges.</summary>
        private static SKBitmap? ResizeToEdge(SKBitmap src, int edge)
        {
            int longest = Math.Max(src.Width, src.Height);
            if (longest <= edge) return null;
            double scale = (double)edge / longest;
            return Resize(src, Math.Max(1, (int)Math.Round(src.Width * scale)), Math.Max(1, (int)Math.Round(src.Height * scale)));
        }

        private static SKBitmap Resize(SKBitmap src, int width, int height)
        {
            // large reductions: mipmaps avoid aliasing; small ones: Mitchell cubic keeps detail
            bool big = src.Width > width * 2 || src.Height > height * 2;
            var sampling = big ? new SKSamplingOptions(SKFilterMode.Linear, SKMipmapMode.Linear) : new SKSamplingOptions(SKCubicResampler.Mitchell);
            return src.Resize(new SKImageInfo(width, height, src.ColorType, src.AlphaType), sampling)
                   ?? throw new InvalidOperationException("Image resize failed.");
        }

        private static bool MayHaveAlpha(SKCodec codec) =>
            codec.EncodedFormat == SKEncodedImageFormat.Png || codec.Info.AlphaType != SKAlphaType.Opaque;

        private static bool HasTransparency(SKBitmap bitmap)
        {
            var span = bitmap.GetPixelSpan();                       // RGBA8888: every 4th byte is alpha
            for (int i = 3; i < span.Length; i += 4)
                if (span[i] != 255) return true;
            return false;
        }

        private static byte[] EncodeJpeg(SKBitmap bitmap, int quality)
        {
            using var image = SKImage.FromBitmap(bitmap);
            using var data = image.Encode(SKEncodedImageFormat.Jpeg, quality);
            return data.ToArray();
        }

        private static byte[] EncodePng(SKBitmap bitmap, bool grayIfPossible = false)
        {
            using var source = grayIfPossible && IsGrayAndOpaque(bitmap) ? ToGray(bitmap) : null;
            using var pixmap = (source ?? bitmap).PeekPixels();
            using var data = pixmap.Encode(new SKPngEncoderOptions(SKPngEncoderFilterFlags.AllFilters, 9));
            return data.ToArray();
        }

        private static bool IsGrayAndOpaque(SKBitmap bitmap)
        {
            var s = bitmap.GetPixelSpan();
            for (int i = 0; i + 3 < s.Length; i += 4)
                if (s[i + 3] != 255 || Math.Abs(s[i] - s[i + 1]) > 8 || Math.Abs(s[i + 1] - s[i + 2]) > 8) return false;
            return true;
        }

        private static SKBitmap ToGray(SKBitmap src)
        {
            var gray = new SKBitmap(new SKImageInfo(src.Width, src.Height, SKColorType.Gray8, SKAlphaType.Opaque));
            using var canvas = new SKCanvas(gray);
            canvas.DrawBitmap(src, 0, 0);
            return gray;
        }

        // ---------- small helpers ----------

        private static async Task<byte[]> ReadAllAsync(Stream input, CancellationToken ct)
        {
            await using var ms = new MemoryStream();
            await input.CopyToAsync(ms, ct);
            return ms.ToArray();
        }

        private static string MimeOf(SKEncodedImageFormat f) => f switch
        {
            SKEncodedImageFormat.Png => "image/png",
            SKEncodedImageFormat.Jpeg => "image/jpeg",
            _ => "application/octet-stream",
        };

        /// <summary>Keeps the uploaded name when its extension matches the real format, otherwise corrects it.</summary>
        private static string NameFor(string fileName, SKEncodedImageFormat f)
        {
            string ext = Path.GetExtension(fileName).ToLowerInvariant();
            bool matches = f == SKEncodedImageFormat.Png ? ext == ".png" : ext is ".jpg" or ".jpeg";
            return matches ? fileName : WithExtension(fileName, f == SKEncodedImageFormat.Png ? ".png" : ".jpg");
        }

        private static string WithExtension(string fileName, string ext) => Path.GetFileNameWithoutExtension(fileName) + ext;
    }

    /// <summary>
    /// Finds metadata blocks without decoding: JPEG APP1 (EXIF / XMP) and APP13 (IPTC); PNG eXIf, tEXt, zTXt, iTXt.
    /// Used to decide whether an otherwise clean original can be kept.
    /// </summary>
    public static class ImageMetadataScanner
    {
        public static bool HasMetadata(ReadOnlySpan<byte> d)
        {
            if (d.Length >= 4 && d[0] == 0xFF && d[1] == 0xD8) return JpegHasMetadata(d);
            if (d.Length >= 8 && d[0] == 0x89 && d[1] == 0x50 && d[2] == 0x4E && d[3] == 0x47) return PngHasMetadata(d);
            return false;
        }

        private static bool JpegHasMetadata(ReadOnlySpan<byte> d)
        {
            int i = 2;
            while (i + 4 <= d.Length)
            {
                if (d[i] != 0xFF) return false;                 // not a marker: stop scanning
                byte marker = d[i + 1];
                if (marker == 0xFF) { i++; continue; }          // fill byte
                if (marker is 0xD9 or 0xDA) return false;      // end of image / start of scan: metadata comes before
                if (marker is >= 0xD0 and <= 0xD7 or 0x01) { i += 2; continue; }
                int len = (d[i + 2] << 8) | d[i + 3];
                if (marker is 0xE1 or 0xED) return true;       // APP1 EXIF / XMP, APP13 IPTC
                i += 2 + len;
            }
            return false;
        }

        private static bool PngHasMetadata(ReadOnlySpan<byte> d)
        {
            int i = 8;
            while (i + 8 <= d.Length)
            {
                int len = (d[i] << 24) | (d[i + 1] << 16) | (d[i + 2] << 8) | d[i + 3];
                var type = d.Slice(i + 4, 4);
                if (type.SequenceEqual("eXIf"u8) || type.SequenceEqual("tEXt"u8) || type.SequenceEqual("zTXt"u8) || type.SequenceEqual("iTXt"u8))
                    return true;
                if (type.SequenceEqual("IEND"u8) || len < 0) return false;
                i += 12 + len;
            }
            return false;
        }
    }
}
