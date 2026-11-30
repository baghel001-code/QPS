namespace Application.Interfaces.V1
{
    /// <summary>
    /// Result of compressing one uploaded image. On success <see cref="Bytes"/> holds the file to store, and
    /// <see cref="FileName"/> / <see cref="ContentType"/> match its real format (the extension may change, e.g. a photo
    /// uploaded as .png is stored as .jpg). On failure <see cref="Error"/> is a message for the user.
    /// </summary>
    public sealed record ImageCompressionResult(
        bool Success, byte[] Bytes, string FileName, string ContentType, string? Error = null, string? Warning = null)
    {
        public static ImageCompressionResult Fail(string fileName, string error) => new(false, [], fileName, "", error);
    }

    /// <summary>The one place uploaded images are checked, rotated, cleaned of metadata, resized and compressed.</summary>
    public interface IImageCompressor
    {
        /// <summary>True for the file types the compressor handles (.jpg, .jpeg, .png).</summary>
        bool IsCompressible(string fileName);

        /// <summary>
        /// Compresses a photo or picture: refuses oversized pixel counts before decoding, applies the EXIF rotation,
        /// removes EXIF / IPTC / XMP metadata (GPS, device), limits the longest side, stores photos as JPEG and images
        /// with transparency as PNG, and keeps the original when compression would not help.
        /// </summary>
        Task<ImageCompressionResult> CompressAsync(Stream input, string fileName, int? maxEdge = null, int? jpegQuality = null,
                                                   CancellationToken ct = default);

        /// <summary>Compresses a signature to a small palette PNG, narrowing it until it fits <paramref name="targetBytes"/>.</summary>
        Task<ImageCompressionResult> CompressSignatureAsync(Stream input, string fileName, int targetBytes, CancellationToken ct = default);
    }
}
