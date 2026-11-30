using System.Diagnostics;

namespace QPS.Tests.Images
{
    /// <summary>
    /// [Fact] that runs only when Node.js, the "playwright" package and its Chromium are installed;
    /// otherwise the test is reported as skipped with the reason.
    /// </summary>
    public sealed class BrowserFactAttribute : FactAttribute
    {
        private static readonly Lazy<string?> MissingReason = new(() =>
        {
            const string probe = "const {chromium}=require('playwright');process.exit(require('fs').existsSync(chromium.executablePath())?0:3)";
            try
            {
                var (code, _) = BrowserImageCompressionTests.Node($"-e \"{probe}\"", TimeSpan.FromSeconds(30));
                return code switch
                {
                    0 => null,
                    3 => "Playwright's Chromium is not installed (npx playwright install chromium)",
                    _ => "the Node.js package \"playwright\" is not installed",
                };
            }
            catch (Exception ex)
            {
                return $"Node.js is not available ({ex.Message})";
            }
        });

        public BrowserFactAttribute()
        {
            if (MissingReason.Value is { } reason) Skip = reason;
        }
    }

    /// <summary>
    /// Runs tests/browser/image-compress.test.mjs: Admin/wwwroot/js/image-compress.js in a real Chromium
    /// (header reading, resize, rotation, metadata removal, format choice, and the file-input interception).
    /// </summary>
    public class BrowserImageCompressionTests
    {
        [BrowserFact]
        public void The_browser_image_compressor_passes_its_tests_in_Chromium()
        {
            var script = Path.Combine(RepoRoot(), "tests", "browser", "image-compress.test.mjs");
            var (code, output) = Node($"\"{script}\"", TimeSpan.FromMinutes(5));
            Assert.True(code == 0, output);
            Assert.Contains(" 0 failed", output);
        }

        internal static (int ExitCode, string Output) Node(string args, TimeSpan timeout)
        {
            var psi = new ProcessStartInfo("node", args)
            {
                RedirectStandardOutput = true, RedirectStandardError = true, UseShellExecute = false,
                WorkingDirectory = RepoRoot(),
            };
            using var p = Process.Start(psi) ?? throw new InvalidOperationException("node did not start");
            var stdout = p.StandardOutput.ReadToEndAsync();
            var stderr = p.StandardError.ReadToEndAsync();
            if (!p.WaitForExit(timeout))
            {
                p.Kill(entireProcessTree: true);
                return (-1, "timed out\n" + stdout.Result + stderr.Result);
            }
            return (p.ExitCode, stdout.Result + stderr.Result);
        }

        private static string RepoRoot()
        {
            for (var dir = new DirectoryInfo(AppContext.BaseDirectory); dir != null; dir = dir.Parent)
                if (File.Exists(Path.Combine(dir.FullName, "QPS.sln"))) return dir.FullName;
            throw new DirectoryNotFoundException("QPS.sln not found above " + AppContext.BaseDirectory);
        }
    }
}
