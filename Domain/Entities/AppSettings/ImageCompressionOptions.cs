namespace Domain.Entities.AppSettings
{
    /// <summary>"ImageCompression" section of the portal's appsettings.json (shared image upload compressor).</summary>
    public sealed class ImageCompressionOptions
    {
        public const string SectionName = "ImageCompression";

        /// <summary>Longest side after compression, in pixels (width or height). Smaller images are never enlarged.</summary>
        public int MaxEdge { get; set; } = 1600;

        /// <summary>JPEG quality for photos (1-100).</summary>
        public int JpegQuality { get; set; } = 80;

        /// <summary>Images with more pixels than this are refused before they are decoded (protects server memory).</summary>
        public int MaxMegapixels { get; set; } = 40;

        /// <summary>How many images the server decodes / encodes at the same time.</summary>
        public int MaxConcurrent { get; set; } = 2;
    }
}
