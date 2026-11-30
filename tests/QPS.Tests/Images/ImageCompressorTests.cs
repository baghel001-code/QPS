using Application.Interfaces.V1;
using Domain.Entities.AppSettings;
using Infrastructure.ServicesConfiguration;
using Infrastructure.Services.V1;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Options;
using SkiaSharp;

namespace QPS.Tests.Images
{
    /// <summary>
    /// Server-side image compressor (SkiaSharp). Images are generated here; EXIF blocks (orientation, GPS, camera)
    /// are written by <see cref="TestImages.WithExif"/> because Skia does not write metadata.
    /// </summary>
    public class ImageCompressorTests
    {
        private static ImageCompressor Compressor(int maxEdge = 1600, int maxMegapixels = 40, int maxConcurrent = 2) =>
            new(Options.Create(new ImageCompressionOptions { MaxEdge = maxEdge, JpegQuality = 80, MaxMegapixels = maxMegapixels, MaxConcurrent = maxConcurrent }));

        private static Task<ImageCompressionResult> Run(byte[] data, string name, ImageCompressor? c = null, int? maxEdge = null) =>
            (c ?? Compressor()).CompressAsync(new MemoryStream(data), name, maxEdge);

        // ---------- safety ----------

        [Fact]
        public async Task A_decompression_bomb_is_refused_from_the_header_without_decoding_it()
        {
            var bomb = TestImages.PngHeaderOnly(16000, 16000);   // valid header, 1 GB of pixels if decoded
            long before = GC.GetTotalAllocatedBytes(precise: true);

            var r = await Run(bomb, "bomb.png");

            long allocated = GC.GetTotalAllocatedBytes(precise: true) - before;
            Assert.False(r.Success);
            Assert.Contains("too large (16000 x 16000 pixels)", r.Error);
            Assert.True(allocated < 20L * 1024 * 1024, $"allocated {allocated / 1024 / 1024} MB");
        }

        [Theory]
        [InlineData("not-an-image.jpg", "hello, I am text")]
        [InlineData("empty.png", "")]
        public async Task Files_that_are_not_images_get_a_message_not_an_exception(string name, string content)
        {
            var r = await Run(System.Text.Encoding.UTF8.GetBytes(content), name);
            Assert.False(r.Success);
            Assert.Contains($"'{name}'", r.Error);
        }

        // ---------- size ----------

        [Fact]
        public async Task A_large_photo_is_resized_to_the_longest_side_limit_and_stored_as_jpeg()
        {
            using var photo = TestImages.Photo(4000, 3000);
            var r = await Run(TestImages.Jpeg(photo), "site.jpg");

            Assert.True(r.Success);
            Assert.Equal((1600, 1200, SKEncodedImageFormat.Jpeg), TestImages.Identify(r.Bytes));
            Assert.Equal(("site.jpg", "image/jpeg"), (r.FileName, r.ContentType));
        }

        [Fact]
        public async Task A_tall_image_is_limited_by_its_height_too()
        {
            using var tall = TestImages.Photo(1000, 12000);
            var (w, h, _) = TestImages.Identify((await Run(TestImages.Jpeg(tall), "scan.jpg")).Bytes);
            Assert.Equal((133, 1600), (w, h));
        }

        [Fact]
        public async Task A_small_image_is_never_enlarged_and_the_limit_can_be_overridden()
        {
            using var photo = TestImages.Photo(800, 600);
            var withExif = TestImages.WithExif(TestImages.Jpeg(photo), orientation: 1);   // metadata present, so it is re-encoded
            Assert.Equal(800, TestImages.Identify((await Run(withExif, "small.jpg")).Bytes).W);
            Assert.Equal(400, TestImages.Identify((await Run(withExif, "small.jpg", maxEdge: 400)).Bytes).W);
        }

        [Fact]
        public async Task A_photo_uploaded_as_png_is_stored_as_a_much_smaller_jpeg()
        {
            using var photo = TestImages.Photo(3000, 2000);
            var png = TestImages.Png(photo);
            var r = await Run(png, "photo.PNG");

            Assert.Equal(("photo.jpg", "image/jpeg"), (r.FileName, r.ContentType));
            Assert.Equal(SKEncodedImageFormat.Jpeg, TestImages.Identify(r.Bytes).F);
            Assert.True(r.Bytes.Length * 5 < png.Length, $"{r.Bytes.Length} vs {png.Length}");
        }

        [Fact]
        public async Task An_already_small_clean_jpeg_is_kept_as_it_is()
        {
            using var photo = TestImages.Photo(900, 600);
            var original = TestImages.Jpeg(photo, quality: 60);   // re-encoding at 80 would make it bigger

            var r = await Run(original, "ok.jpeg");

            Assert.Equal(original, r.Bytes);
            Assert.Equal(("ok.jpeg", "image/jpeg"), (r.FileName, r.ContentType));
        }

        [Fact]
        public async Task A_file_already_compressed_in_the_browser_is_not_compressed_a_second_time()
        {
            using var photo = TestImages.Photo(1600, 1200);
            var fromBrowser = TestImages.Jpeg(photo, quality: 80);   // what image-compress.js uploads

            var r = await Run(fromBrowser, "site.jpg");

            Assert.Equal(fromBrowser, r.Bytes);
        }

        // ---------- metadata and orientation ----------

        [Fact]
        public async Task GPS_device_and_other_exif_data_are_removed()
        {
            using var photo = TestImages.Photo(2000, 1500);
            var withExif = TestImages.WithExif(TestImages.Jpeg(photo), orientation: 1);
            Assert.True(ImageMetadataScanner.HasMetadata(withExif));

            var r = await Run(withExif, "factory.jpg");

            Assert.False(ImageMetadataScanner.HasMetadata(r.Bytes));
        }

        [Theory]
        [InlineData(6, 1200, 1600)]   // rotate 90° clockwise
        [InlineData(8, 1200, 1600)]   // rotate 90° anticlockwise
        [InlineData(3, 1600, 1200)]   // rotate 180°
        public async Task A_rotated_phone_photo_is_turned_upright_before_the_metadata_is_removed(ushort orientation, int w, int h)
        {
            using var photo = TestImages.Photo(4000, 3000);   // stored landscape, EXIF says how to turn it
            var r = await Run(TestImages.WithExif(TestImages.Jpeg(photo), orientation), "portrait.jpg");

            using var codec = SKCodec.Create(new SKMemoryStream(r.Bytes));
            Assert.Equal((w, h), (codec.Info.Width, codec.Info.Height));
            Assert.Equal(SKEncodedOrigin.TopLeft, codec.EncodedOrigin);
            Assert.False(ImageMetadataScanner.HasMetadata(r.Bytes));
        }

        [Fact]
        public async Task Rotation_moves_the_pixels_not_just_the_size()
        {
            // 40x20 image: left half red, right half blue. EXIF 6 (rotate 90° clockwise) → top red, bottom blue.
            using var bmp = new SKBitmap(new SKImageInfo(40, 20, SKColorType.Rgba8888, SKAlphaType.Premul));
            using (var c = new SKCanvas(bmp))
            {
                c.Clear(SKColors.Blue);
                using var p = new SKPaint { Color = SKColors.Red };
                c.DrawRect(0, 0, 20, 20, p);
            }
            var r = await Run(TestImages.WithExif(TestImages.Png(bmp, asJpegQuality: 100), 6), "r.jpg");

            using var back = SKBitmap.Decode(r.Bytes);
            Assert.Equal((20, 40), (back.Width, back.Height));
            Assert.True(back.GetPixel(10, 5).Red > 200 && back.GetPixel(10, 5).Blue < 60, back.GetPixel(10, 5).ToString());
            Assert.True(back.GetPixel(10, 35).Blue > 200 && back.GetPixel(10, 35).Red < 60, back.GetPixel(10, 35).ToString());
        }

        // ---------- format ----------

        [Fact]
        public async Task A_transparent_image_stays_png_even_when_named_jpg()
        {
            using var logo = new SKBitmap(new SKImageInfo(400, 300, SKColorType.Rgba8888, SKAlphaType.Premul));
            logo.Erase(SKColors.Transparent);
            for (int x = 0; x < 200; x++) for (int y = 0; y < 150; y++) logo.SetPixel(x, y, new SKColor(255, 0, 0, 255));

            var r = await Run(TestImages.Png(logo), "logo.jpg");

            Assert.Equal(("logo.png", "image/png"), (r.FileName, r.ContentType));
            using var back = SKBitmap.Decode(r.Bytes);
            Assert.Equal(0, back.GetPixel(300, 200).Alpha);
            Assert.Equal(255, back.GetPixel(10, 10).Alpha);
        }

        [Fact]
        public async Task A_kept_original_gets_the_extension_of_its_real_format()
        {
            using var tiny = new SKBitmap(new SKImageInfo(40, 40, SKColorType.Rgba8888, SKAlphaType.Premul));
            tiny.Erase(SKColors.Transparent);
            var r = await Run(TestImages.Png(tiny), "icon.jpg");      // tiny transparent PNG: nothing to gain, original kept
            Assert.Equal(("icon.png", "image/png"), (r.FileName, r.ContentType));
        }

        [Theory]
        [InlineData("a.jpg", true)]
        [InlineData("a.JPEG", true)]
        [InlineData("a.png", true)]
        [InlineData("a.pdf", false)]
        [InlineData("a.docx", false)]
        [InlineData("noextension", false)]
        public void Only_jpg_and_png_are_compressed(string name, bool expected) =>
            Assert.Equal(expected, Compressor().IsCompressible(name));

        [Fact]
        public void The_metadata_scanner_finds_exif_and_png_text_and_ignores_clean_files()
        {
            using var photo = TestImages.Photo(64, 64);
            Assert.False(ImageMetadataScanner.HasMetadata(TestImages.Jpeg(photo)));
            Assert.True(ImageMetadataScanner.HasMetadata(TestImages.WithExif(TestImages.Jpeg(photo), 1)));
            Assert.False(ImageMetadataScanner.HasMetadata(TestImages.Png(photo)));
            Assert.True(ImageMetadataScanner.HasMetadata(TestImages.WithPngText(TestImages.Png(photo), "Author", "someone")));
            Assert.False(ImageMetadataScanner.HasMetadata("not an image"u8));
        }

        // ---------- signature ----------

        [Fact]
        public async Task A_signature_photo_is_reduced_to_a_small_png()
        {
            using var sig = TestImages.Signature(2000, 700);
            var r = await Compressor().CompressSignatureAsync(new MemoryStream(TestImages.WithExif(TestImages.Jpeg(sig), 1)), "sign.jpg", 10 * 1024);

            Assert.True(r.Success);
            Assert.Null(r.Warning);
            Assert.True(r.Bytes.Length <= 10 * 1024, $"{r.Bytes.Length} bytes");
            var (w, _, f) = TestImages.Identify(r.Bytes);
            Assert.True(w <= 350);
            Assert.Equal(SKEncodedImageFormat.Png, f);
            Assert.False(ImageMetadataScanner.HasMetadata(r.Bytes));
            Assert.Equal(("sign.png", "image/png"), (r.FileName, r.ContentType));
        }

        [Fact]
        public async Task A_signature_that_cannot_reach_the_target_comes_back_with_a_warning()
        {
            using var noisy = TestImages.Photo(1200, 800);
            var r = await Compressor().CompressSignatureAsync(new MemoryStream(TestImages.Png(noisy)), "noise.png", 1024);

            Assert.True(r.Success);
            Assert.Contains("could not be reached", r.Warning);
        }

        // ---------- service ----------

        [Fact]
        public async Task Parallel_uploads_are_all_processed_with_the_concurrency_limit()
        {
            var c = Compressor(maxConcurrent: 1);
            using var photo = TestImages.Photo(2400, 1800);
            var data = TestImages.Jpeg(photo);

            var results = await Task.WhenAll(Enumerable.Range(0, 4).Select(i => c.CompressAsync(new MemoryStream(data), $"p{i}.jpg")));

            Assert.All(results, r => Assert.True(r.Success));
        }

        [Fact]
        public void The_compressor_is_registered_as_a_singleton_by_AddInfrastructure_and_reads_its_settings()
        {
            var config = new ConfigurationBuilder()
                .AddInMemoryCollection(new Dictionary<string, string?> { ["ImageCompression:MaxEdge"] = "1234" }).Build();
            var services = new ServiceCollection();
            services.Configure<ImageCompressionOptions>(config.GetSection(ImageCompressionOptions.SectionName));   // as in Admin/Program.cs
            services.AddInfrastructure(0, Path.Combine(Path.GetTempPath(), "qps-test-logs") + Path.DirectorySeparatorChar,
                                       new Serilog.Core.LoggingLevelSwitch());
            using var sp = services.BuildServiceProvider();

            var a = sp.GetRequiredService<IImageCompressor>();
            Assert.IsType<ImageCompressor>(a);
            Assert.Same(a, sp.GetRequiredService<IImageCompressor>());
            Assert.Equal(1234, sp.GetRequiredService<IOptions<ImageCompressionOptions>>().Value.MaxEdge);
        }
    }

    /// <summary>Test images built with SkiaSharp, plus hand-written EXIF / PNG text blocks.</summary>
    public static class TestImages
    {
        /// <summary>Photo-like content (gradient + noise) so JPEG / PNG sizes behave like a real photo.</summary>
        public static SKBitmap Photo(int w, int h)
        {
            var bmp = new SKBitmap(new SKImageInfo(w, h, SKColorType.Rgba8888, SKAlphaType.Premul));
            var px = bmp.GetPixelSpan();
            var r = new Random(1);
            for (int y = 0; y < h; y++)
                for (int x = 0; x < w; x++)
                {
                    int i = (y * w + x) * 4;
                    px[i] = (byte)Math.Clamp(x * 255 / w + r.Next(-20, 20), 0, 255);
                    px[i + 1] = (byte)Math.Clamp(y * 255 / h + r.Next(-20, 20), 0, 255);
                    px[i + 2] = (byte)r.Next(90, 160);
                    px[i + 3] = 255;
                }
            return bmp;
        }

        public static SKBitmap Signature(int w, int h)
        {
            var bmp = new SKBitmap(new SKImageInfo(w, h, SKColorType.Rgba8888, SKAlphaType.Premul));
            using var c = new SKCanvas(bmp);
            c.Clear(SKColors.White);
            using var pen = new SKPaint { Color = new SKColor(10, 10, 60), StrokeWidth = 7, IsStroke = true, IsAntialias = true };
            using var path = new SKPath();
            path.MoveTo(0, h / 2f);
            for (int x = 0; x < w; x += 4) path.LineTo(x, (float)(h / 2.0 + Math.Sin(x / 25.0) * h / 4));
            c.DrawPath(path, pen);
            return bmp;
        }

        public static byte[] Jpeg(SKBitmap b, int quality = 92)
        {
            using var img = SKImage.FromBitmap(b);
            using var d = img.Encode(SKEncodedImageFormat.Jpeg, quality);
            return d.ToArray();
        }

        /// <summary>PNG (or, with <paramref name="asJpegQuality"/>, a JPEG) of the bitmap.</summary>
        public static byte[] Png(SKBitmap b, int? asJpegQuality = null)
        {
            if (asJpegQuality is int q) return Jpeg(b, q);
            using var img = SKImage.FromBitmap(b);
            using var d = img.Encode(SKEncodedImageFormat.Png, 100);
            return d.ToArray();
        }

        public static (int W, int H, SKEncodedImageFormat F) Identify(byte[] data)
        {
            using var codec = SKCodec.Create(new SKMemoryStream(data));
            return (codec.Info.Width, codec.Info.Height, codec.EncodedFormat);
        }

        /// <summary>Inserts an APP1 EXIF block (Orientation, camera Model, GPS latitude) right after the JPEG SOI marker.</summary>
        public static byte[] WithExif(byte[] jpeg, ushort orientation)
        {
            var t = new List<byte>();
            void U16(int v) { t.Add((byte)v); t.Add((byte)(v >> 8)); }                  // little endian ("II")
            void U32(int v) { U16(v & 0xFFFF); U16(v >> 16); }
            void Entry(int tag, int type, int count, int value) { U16(tag); U16(type); U32(count); U32(value); }

            t.AddRange("II"u8.ToArray()); U16(42); U32(8);                           // TIFF header, IFD0 at 8
            U16(3);                                                                   // IFD0: 3 entries, sorted by tag
            Entry(0x0110, 2, 7, 50);                                                  // Model "PhoneX\0" at 50
            Entry(0x0112, 3, 1, orientation);                                         // Orientation
            Entry(0x8825, 4, 1, 58);                                                  // GPS IFD at 58
            U32(0);                                                                   // no next IFD (ends at 50)
            t.AddRange("PhoneX\0"u8.ToArray()); t.Add(0);                             // 50..58
            U16(2);                                                                   // GPS IFD: 2 entries
            Entry(0x0001, 2, 2, 'N');                                                 // GPSLatitudeRef "N"
            Entry(0x0002, 5, 3, 88);                                                  // GPSLatitude 3 rationals at 88
            U32(0);                                                                   // ends at 88
            foreach (var (n, d) in new[] { (19, 1), (4, 1), (0, 1) }) { U32(n); U32(d); }

            var app1 = new List<byte> { 0xFF, 0xE1 };
            int len = 2 + 6 + t.Count;
            app1.Add((byte)(len >> 8)); app1.Add((byte)len);
            app1.AddRange("Exif\0\0"u8.ToArray());
            app1.AddRange(t);
            return [.. jpeg.Take(2), .. app1, .. jpeg.Skip(2)];
        }

        /// <summary>Inserts a tEXt chunk after IHDR (the CRC is not checked by the scanner).</summary>
        public static byte[] WithPngText(byte[] png, string key, string value)
        {
            var data = System.Text.Encoding.Latin1.GetBytes(key + "\0" + value);
            var chunk = new List<byte> { (byte)(data.Length >> 24), (byte)(data.Length >> 16), (byte)(data.Length >> 8), (byte)data.Length };
            chunk.AddRange("tEXt"u8.ToArray()); chunk.AddRange(data); chunk.AddRange(new byte[4]);
            int afterIhdr = 8 + 12 + 13;
            return [.. png.Take(afterIhdr), .. chunk, .. png.Skip(afterIhdr)];
        }

        /// <summary>A small PNG whose header claims the given size, with only the first rows of data (what an attacker would send).</summary>
        public static byte[] PngHeaderOnly(int w, int h)
        {
            var b = new List<byte> { 0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13 };
            b.AddRange("IHDR"u8.ToArray());
            void Be32(int v) { b.Add((byte)(v >> 24)); b.Add((byte)(v >> 16)); b.Add((byte)(v >> 8)); b.Add((byte)v); }
            Be32(w); Be32(h);
            b.AddRange(new byte[] { 8, 6, 0, 0, 0 });                                  // 8-bit RGBA
            var crc = Crc32(b.Skip(12).ToArray()); Be32((int)crc);
            // a little real image data (the first rows, zlib-compressed) so decoders accept the file, as with a real attack file
            using var z = new MemoryStream();
            using (var zs = new System.IO.Compression.ZLibStream(z, System.IO.Compression.CompressionLevel.Optimal, leaveOpen: true))
                zs.Write(new byte[(w * 4 + 1) * 4]);
            var idat = z.ToArray();
            Be32(idat.Length); int start = b.Count; b.AddRange("IDAT"u8.ToArray()); b.AddRange(idat);
            Be32((int)Crc32(b.Skip(start).ToArray()));
            b.AddRange(new byte[] { 0, 0, 0, 0 }); b.AddRange("IEND"u8.ToArray()); b.AddRange(new byte[] { 0xAE, 0x42, 0x60, 0x82 });
            return [.. b];
        }

        private static uint Crc32(byte[] data)
        {
            uint c = 0xFFFFFFFF;
            foreach (var x in data)
            {
                c ^= x;
                for (int k = 0; k < 8; k++) c = (c & 1) != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1;
            }
            return c ^ 0xFFFFFFFF;
        }
    }
}
