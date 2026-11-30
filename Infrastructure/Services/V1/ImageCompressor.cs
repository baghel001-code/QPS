using Application.Interfaces.V1;
using Domain.Entities.AppSettings;
using Microsoft.Extensions.Options;
using SixLabors.ImageSharp;
using SixLabors.ImageSharp.Formats;
using SixLabors.ImageSharp.Formats.Jpeg;
using SixLabors.ImageSharp.Formats.Png;
using SixLabors.ImageSharp.Metadata.Profiles.Exif;
using SixLabors.ImageSharp.PixelFormats;
using SixLabors.ImageSharp.Processing;

namespace Infrastructure.Services.V1
{
    /// <summary>
    /// Shared upload image compressor (replaces the copies that were in the portal's upload components).
    /// Order: read the header only → refuse too many pixels → decode (already scaled down when possible) →
    /// apply EXIF rotation → strip metadata → resize by the longest side → JPEG for photos, PNG when transparent →
    /// keep the original when nothing would be gained. Register as a singleton: the decode limit is shared.
    /// </summary>
    public sealed class ImageCompressor : IImageCompressor
    {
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
            var (info, format, error) = await IdentifyAsync(original, fileName, ct);
            if (error is not null) return ImageCompressionResult.Fail(fileName, error);

            bool hasMetadata = info!.Metadata.ExifProfile is not null || info.Metadata.IptcProfile is not null || info.Metadata.XmpProfile is not null;
            bool needsResize = Math.Max(info.Width, info.Height) > edge;
            // PNG can carry transparency even when the header reports no alpha channel (palette + tRNS), so always check PNGs
            bool mayBeTransparent = format is PngFormat || info.PixelType.AlphaRepresentation is not null and not PixelAlphaRepresentation.None;

            await _gate.WaitAsync(ct);
            try
            {
                // decode straight to (about) the target size when the image is larger; never enlarge a small one
                var decoder = new DecoderOptions { MaxFrames = 1 };
                if (needsResize) decoder = new DecoderOptions { MaxFrames = 1, TargetSize = new Size(edge, edge) };

                using var image = await Image.LoadAsync<Rgba32>(decoder, new MemoryStream(original, writable: false), ct);
                bool rotated = Orientation(image) is not (null or 1);

                image.Mutate(x =>
                {
                    x.AutoOrient();
                    if (Math.Max(image.Width, image.Height) > edge)
                        x.Resize(new ResizeOptions { Size = new Size(edge, edge), Mode = ResizeMode.Max });
                });
                StripMetadata(image);

                bool transparent = mayBeTransparent && HasTransparency(image);
                IImageEncoder encoder = transparent
                    ? new PngEncoder { CompressionLevel = PngCompressionLevel.BestCompression }
                    : new JpegEncoder { Quality = quality };

                await using var output = new MemoryStream();
                await image.SaveAsync(output, encoder, ct);
                bool outputIsPng = transparent;

                // nothing to gain: same format, no resize, no rotation, no metadata to remove, and not smaller
                bool sameFormat = outputIsPng ? format is PngFormat : format is JpegFormat;
                if (sameFormat && !needsResize && !rotated && !hasMetadata && output.Length >= original.Length)
                    return new ImageCompressionResult(true, original, NameFor(fileName, format), ContentTypeOf(format));

                return new ImageCompressionResult(true, output.ToArray(), WithExtension(fileName, outputIsPng ? ".png" : ".jpg"),
                                                  outputIsPng ? "image/png" : "image/jpeg");
            }
            catch (Exception ex) when (ex is ImageFormatException or NotSupportedException)
            {
                return ImageCompressionResult.Fail(fileName, $"'{fileName}' could not be read as an image.");
            }
            finally
            {
                _gate.Release();
            }
        }

        public async Task<ImageCompressionResult> CompressSignatureAsync(Stream input, string fileName, int targetBytes, CancellationToken ct = default)
        {
            byte[] original = await ReadAllAsync(input, ct);
            var (_, _, error) = await IdentifyAsync(original, fileName, ct);
            if (error is not null) return ImageCompressionResult.Fail(fileName, error);

            await _gate.WaitAsync(ct);
            try
            {
                using var image = await Image.LoadAsync<Rgba32>(new DecoderOptions { MaxFrames = 1 }, new MemoryStream(original, writable: false), ct);
                image.Mutate(x => x.AutoOrient());
                StripMetadata(image);

                var encoder = new PngEncoder
                {
                    ColorType = PngColorType.Palette,
                    BitDepth = PngBitDepth.Bit8,
                    CompressionLevel = PngCompressionLevel.BestCompression,
                    TransparentColorMode = PngTransparentColorMode.Preserve,
                };

                byte[]? smallest = null;
                for (int width = 350; width >= 150; width -= 50)          // narrower until it fits the target
                {
                    using var copy = image.Clone(x =>
                    {
                        if (image.Width > width) x.Resize(new ResizeOptions { Size = new Size(width, 0), Mode = ResizeMode.Max });
                    });
                    await using var ms = new MemoryStream();
                    await copy.SaveAsync(ms, encoder, ct);
                    var bytes = ms.ToArray();
                    if (smallest is null || bytes.Length < smallest.Length) smallest = bytes;
                    if (bytes.Length <= targetBytes) break;
                }

                string? warning = smallest!.Length > targetBytes
                    ? $"The signature is {smallest.Length / 1024.0:0.0} KB; the {targetBytes / 1024.0:0.#} KB target could not be reached."
                    : null;
                return new ImageCompressionResult(true, smallest, WithExtension(fileName, ".png"), "image/png", Warning: warning);
            }
            catch (Exception ex) when (ex is ImageFormatException or NotSupportedException)
            {
                return ImageCompressionResult.Fail(fileName, $"'{fileName}' could not be read as an image.");
            }
            finally
            {
                _gate.Release();
            }
        }

        // ---------- helpers ----------

        private async Task<(ImageInfo? Info, IImageFormat? Format, string? Error)> IdentifyAsync(byte[] data, string fileName, CancellationToken ct)
        {
            if (data.Length == 0) return (null, null, $"'{fileName}' is empty.");
            try
            {
                var info = await Image.IdentifyAsync(new MemoryStream(data, writable: false), ct);   // header only, no pixels
                long pixels = (long)info.Width * info.Height;
                if (pixels > (long)_opt.MaxMegapixels * 1_000_000)
                    return (info, info.Metadata.DecodedImageFormat, $"'{fileName}' is too large ({info.Width} x {info.Height} pixels). The limit is {_opt.MaxMegapixels} megapixels.");
                return (info, info.Metadata.DecodedImageFormat, null);
            }
            catch (Exception ex) when (ex is ImageFormatException or NotSupportedException)
            {
                return (null, null, $"'{fileName}' is not a valid JPG or PNG image.");
            }
        }

        private static async Task<byte[]> ReadAllAsync(Stream input, CancellationToken ct)
        {
            await using var ms = new MemoryStream();
            await input.CopyToAsync(ms, ct);
            return ms.ToArray();
        }

        private static ushort? Orientation(Image image) =>
            image.Metadata.ExifProfile is { } exif && exif.TryGetValue(ExifTag.Orientation, out var o) ? o.Value : null;

        private static void StripMetadata(Image image)
        {
            image.Metadata.ExifProfile = null;   // GPS location, device, date, thumbnail
            image.Metadata.IptcProfile = null;
            image.Metadata.XmpProfile = null;
            // the ICC colour profile is kept: removing it shifts colours of wide-gamut phone photos
        }

        private static bool HasTransparency(Image<Rgba32> image)
        {
            bool found = false;
            image.ProcessPixelRows(rows =>
            {
                for (int y = 0; y < rows.Height && !found; y++)
                {
                    foreach (ref Rgba32 p in rows.GetRowSpan(y))
                        if (p.A < 255) { found = true; break; }
                }
            });
            return found;
        }

        private static string ContentTypeOf(IImageFormat? format) => format?.DefaultMimeType ?? "application/octet-stream";

        /// <summary>Keeps the uploaded name when its extension matches the real format, otherwise corrects it.</summary>
        private static string NameFor(string fileName, IImageFormat? format)
        {
            string ext = Path.GetExtension(fileName);
            bool matches = format is not null && format.FileExtensions.Any(e => string.Equals("." + e, ext, StringComparison.OrdinalIgnoreCase));
            return matches || format is null ? fileName : WithExtension(fileName, "." + format.FileExtensions.First());
        }

        private static string WithExtension(string fileName, string ext) =>
            Path.GetFileNameWithoutExtension(fileName) + ext;
    }
}
