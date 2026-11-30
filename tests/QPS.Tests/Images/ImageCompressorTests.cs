using Application.Interfaces.V1;
using Domain.Entities.AppSettings;
using Infrastructure.ServicesConfiguration;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.DependencyInjection;
using Infrastructure.Services.V1;
using Microsoft.Extensions.Options;
using SixLabors.ImageSharp;
using SixLabors.ImageSharp.Formats.Jpeg;
using SixLabors.ImageSharp.Formats.Png;
using SixLabors.ImageSharp.Metadata.Profiles.Exif;
using SixLabors.ImageSharp.PixelFormats;

namespace QPS.Tests.Images
{
    /// <summary>The shared upload image compressor used by all portal upload components (generated images, no files).</summary>
    public class ImageCompressorTests
    {
        private static ImageCompressor Compressor(int maxEdge = 1600, int maxMegapixels = 40) =>
            new(Options.Create(new ImageCompressionOptions { MaxEdge = maxEdge, JpegQuality = 80, MaxMegapixels = maxMegapixels, MaxConcurrent = 2 }));

        /// <summary>Photo-like content: gradient plus noise, so JPEG / PNG sizes behave like a real photo.</summary>
        private static Image<Rgba32> Photo(int w, int h)
        {
            var r = new Random(1);
            var img = new Image<Rgba32>(w, h);
            img.ProcessPixelRows(a =>
            {
                for (int y = 0; y < a.Height; y++)
                {
                    var row = a.GetRowSpan(y);
                    for (int x = 0; x < row.Length; x++)
                        row[x] = new Rgba32((byte)Math.Clamp(x * 255 / w + r.Next(-20, 20), 0, 255),
                                            (byte)Math.Clamp(y * 255 / h + r.Next(-20, 20), 0, 255), (byte)r.Next(90, 160), 255);
                }
            });
            return img;
        }

        private static byte[] Jpeg(Image img, int quality = 92) { var ms = new MemoryStream(); img.SaveAsJpeg(ms, new JpegEncoder { Quality = quality }); return ms.ToArray(); }
        private static byte[] Png(Image img) { var ms = new MemoryStream(); img.SaveAsPng(ms, new PngEncoder { CompressionLevel = PngCompressionLevel.BestCompression }); return ms.ToArray(); }

        private static void AddPhoneExif(Image img, ushort orientation = 1)
        {
            var exif = new ExifProfile();   // ImageSharp 3.2 refuses an empty profile, so fill it first
            exif.SetValue(ExifTag.Orientation, orientation);
            exif.SetValue(ExifTag.GPSLatitude, [new Rational(19, 1), new Rational(4, 1), new Rational(0, 1)]);
            exif.SetValue(ExifTag.Model, "PhoneX");
            img.Metadata.ExifProfile = exif;
        }

        private static Task<ImageCompressionResult> Run(byte[] data, string name, ImageCompressor? c = null, int? maxEdge = null) =>
            (c ?? Compressor()).CompressAsync(new MemoryStream(data), name, maxEdge);

        // ---------- safety ----------

        [Fact]
        public async Task A_decompression_bomb_is_refused_from_the_header_without_decoding_it()
        {
            byte[] bomb;
            using (var big = new Image<Rgba32>(16000, 16000)) bomb = Png(big);   // ~1 MB file, 1 GB of pixels
            long before = GC.GetTotalAllocatedBytes(precise: true);

            var r = await Run(bomb, "bomb.png");

            long allocated = GC.GetTotalAllocatedBytes(precise: true) - before;
            Assert.False(r.Success);
            Assert.Contains("too large (16000 x 16000 pixels)", r.Error);
            Assert.True(allocated < 50L * 1024 * 1024, $"allocated {allocated / 1024 / 1024} MB");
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
            using var photo = Photo(4000, 3000);
            var r = await Run(Jpeg(photo), "site.jpg");

            Assert.True(r.Success);
            var info = Image.Identify(r.Bytes);
            Assert.Equal((1600, 1200), (info.Width, info.Height));
            Assert.Equal(("site.jpg", "image/jpeg"), (r.FileName, r.ContentType));
        }

        [Fact]
        public async Task A_tall_image_is_limited_by_its_height_too()
        {
            using var tall = Photo(1000, 12000);
            var info = Image.Identify((await Run(Jpeg(tall), "scan.jpg")).Bytes);
            Assert.Equal(1600, info.Height);
            Assert.Equal(133, info.Width);
        }

        [Fact]
        public async Task A_small_image_is_never_enlarged_and_the_limit_can_be_overridden()
        {
            using var photo = Photo(800, 600);
            AddPhoneExif(photo);   // metadata present, so it is re-encoded
            Assert.Equal(800, Image.Identify((await Run(Jpeg(photo), "small.jpg")).Bytes).Width);
            Assert.Equal(400, Image.Identify((await Run(Jpeg(photo), "small.jpg", maxEdge: 400)).Bytes).Width);
        }

        [Fact]
        public async Task A_photo_uploaded_as_png_is_stored_as_a_much_smaller_jpeg()
        {
            using var photo = Photo(3000, 2000);
            var png = Png(photo);
            var r = await Run(png, "photo.PNG");

            Assert.Equal(("photo.jpg", "image/jpeg"), (r.FileName, r.ContentType));
            Assert.Equal("JPEG", Image.DetectFormat(r.Bytes).Name);
            Assert.True(r.Bytes.Length * 5 < png.Length, $"{r.Bytes.Length} vs {png.Length}");
        }

        [Fact]
        public async Task An_already_small_clean_jpeg_is_kept_as_it_is()
        {
            using var photo = Photo(900, 600);
            var original = Jpeg(photo, quality: 60);   // re-encoding at 80 would make it bigger

            var r = await Run(original, "ok.jpeg");

            Assert.Equal(original, r.Bytes);
            Assert.Equal(("ok.jpeg", "image/jpeg"), (r.FileName, r.ContentType));
        }

        // ---------- metadata and orientation ----------

        [Fact]
        public async Task GPS_device_and_other_exif_data_are_removed()
        {
            using var photo = Photo(2000, 1500);
            AddPhoneExif(photo);

            var r = await Run(Jpeg(photo), "factory.jpg");

            Assert.Null(Image.Identify(r.Bytes).Metadata.ExifProfile);
        }

        [Fact]
        public async Task A_rotated_phone_photo_is_turned_upright_before_the_metadata_is_removed()
        {
            using var photo = Photo(4000, 3000);   // stored landscape, EXIF says "rotate 90°" (portrait photo)
            AddPhoneExif(photo, orientation: 6);

            var info = Image.Identify((await Run(Jpeg(photo), "portrait.jpg")).Bytes);

            Assert.Equal((1200, 1600), (info.Width, info.Height));
            Assert.Null(info.Metadata.ExifProfile);
        }

        // ---------- format ----------

        [Fact]
        public async Task A_transparent_image_stays_png_even_when_named_jpg()
        {
            using var logo = new Image<Rgba32>(400, 300, new Rgba32(0, 0, 0, 0));
            logo[10, 10] = new Rgba32(255, 0, 0, 255);

            var r = await Run(Png(logo), "logo.jpg");

            Assert.Equal(("logo.png", "image/png"), (r.FileName, r.ContentType));
            using var back = Image.Load<Rgba32>(r.Bytes);
            Assert.Equal(0, back[100, 100].A);
            Assert.Equal(255, back[10, 10].A);
        }

        [Fact]
        public async Task A_kept_original_gets_the_extension_of_its_real_format()
        {
            using var tiny = new Image<Rgba32>(40, 40, new Rgba32(0, 0, 0, 0));
            var r = await Run(Png(tiny), "icon.jpg");      // tiny transparent PNG: nothing to gain, original kept
            Assert.Equal(("icon.png", "image/png"), (r.FileName, r.ContentType));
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

        [Theory]
        [InlineData("a.jpg", true)]
        [InlineData("a.JPEG", true)]
        [InlineData("a.png", true)]
        [InlineData("a.pdf", false)]
        [InlineData("a.docx", false)]
        [InlineData("noextension", false)]
        public void Only_jpg_and_png_are_compressed(string name, bool expected) =>
            Assert.Equal(expected, Compressor().IsCompressible(name));

        // ---------- signature ----------

        private static Image<Rgba32> Signature(int w, int h)
        {
            var img = new Image<Rgba32>(w, h, new Rgba32(255, 255, 255, 255));
            for (int x = 0; x < w; x++)                                     // a wavy pen stroke
            {
                int y = (int)(h / 2 + Math.Sin(x / 25.0) * h / 4);
                for (int t = -3; t <= 3; t++) if (y + t >= 0 && y + t < h) img[x, y + t] = new Rgba32(10, 10, 60, 255);
            }
            return img;
        }

        [Fact]
        public async Task A_signature_photo_is_reduced_to_a_small_png()
        {
            using var sig = Signature(2000, 700);
            AddPhoneExif(sig);
            var r = await Compressor().CompressSignatureAsync(new MemoryStream(Jpeg(sig)), "sign.jpg", 10 * 1024);

            Assert.True(r.Success);
            Assert.Null(r.Warning);
            Assert.True(r.Bytes.Length <= 10 * 1024, $"{r.Bytes.Length} bytes");
            var info = Image.Identify(r.Bytes);
            Assert.True(info.Width <= 350);
            Assert.Null(info.Metadata.ExifProfile);
            Assert.Equal(("sign.png", "image/png"), (r.FileName, r.ContentType));
        }

        [Fact]
        public async Task A_signature_that_cannot_reach_the_target_comes_back_with_a_warning()
        {
            using var noisy = Photo(1200, 800);
            var r = await Compressor().CompressSignatureAsync(new MemoryStream(Png(noisy)), "noise.png", 1024);

            Assert.True(r.Success);
            Assert.NotNull(r.Warning);
            Assert.Contains("could not be reached", r.Warning);
        }

        [Fact]
        public async Task Parallel_uploads_are_all_processed_with_the_concurrency_limit()
        {
            var c = new ImageCompressor(Options.Create(new ImageCompressionOptions { MaxConcurrent = 1 }));
            using var photo = Photo(2400, 1800);
            var data = Jpeg(photo);

            var results = await Task.WhenAll(Enumerable.Range(0, 4).Select(i => c.CompressAsync(new MemoryStream(data), $"p{i}.jpg")));

            Assert.All(results, r => Assert.True(r.Success));
        }
    }
}
