using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace Domain.Security
{
    /// <summary>Who a portal request to QPSApi is made for: the signed-in employee or vendor, or the portal itself.</summary>
    public sealed record CallerIdentity(string UserCode, string AccountType)
    {
        public const string Employee = "Employee";
        public const string Vendor = "Vendor";
        public const string SystemType = "System";

        /// <summary>The portal's own work: start-up, sign-in before a user exists, background jobs.</summary>
        public static readonly CallerIdentity System = new("system", SystemType);
    }

    /// <summary>
    /// The current caller for code that has no direct access to the user (for example the API client, a singleton).
    /// Set per circuit event and per HTTP request by the portal; flows with async calls.
    /// </summary>
    public static class CallerContext
    {
        private static readonly AsyncLocal<CallerIdentity?> _current = new();

        public static CallerIdentity Current => _current.Value ?? CallerIdentity.System;

        public static IDisposable Use(CallerIdentity identity)
        {
            var previous = _current.Value;
            _current.Value = identity;
            return new Restore(previous);
        }

        private sealed class Restore(CallerIdentity? previous) : IDisposable
        {
            public void Dispose() => _current.Value = previous;
        }
    }

    /// <summary>
    /// Header X-QPS-Caller sent by the portal on every call to QPSApi:
    ///   v1.{base64url(json)}.{base64url(HMAC-SHA256(key, "v1." + base64url(json)))}
    /// The JSON holds the caller, the HTTP method and path it is valid for, when it was made and a one-time nonce.
    /// Without the signing key nobody can make one, and a captured header only works once, for one endpoint,
    /// for <see cref="MaxAge"/>.
    /// </summary>
    public static class CallerAssertion
    {
        public const string HeaderName = "X-QPS-Caller";
        public static readonly TimeSpan MaxAge = TimeSpan.FromMinutes(2);
        private const string Version = "v1";

        public sealed record Payload(
            [property: JsonPropertyName("u")] string UserCode,
            [property: JsonPropertyName("t")] string AccountType,
            [property: JsonPropertyName("m")] string Method,
            [property: JsonPropertyName("p")] string Path,
            [property: JsonPropertyName("iat")] long IssuedAt,
            [property: JsonPropertyName("n")] string Nonce);

        public static string Create(byte[] key, CallerIdentity caller, string method, string path, DateTimeOffset now)
        {
            var payload = new Payload(caller.UserCode, caller.AccountType, method.ToUpperInvariant(), NormalizePath(path),
                                      now.ToUnixTimeSeconds(), Convert.ToHexString(RandomNumberGenerator.GetBytes(16)));
            var body = Version + "." + B64(JsonSerializer.SerializeToUtf8Bytes(payload));
            return body + "." + B64(HMACSHA256.HashData(key, Encoding.ASCII.GetBytes(body)));
        }

        /// <summary>Checks signature, endpoint and age. The caller must also check the nonce was not used before.</summary>
        public static bool TryVerify(byte[] key, string? header, string method, string path, DateTimeOffset now,
                                     out Payload? payload, out string reason)
        {
            payload = null;
            var parts = (header ?? "").Split('.');
            if (parts.Length != 3 || parts[0] != Version) { reason = "missing or malformed"; return false; }

            byte[] signature;
            try { signature = FromB64(parts[2]); }
            catch (FormatException) { reason = "malformed signature"; return false; }
            var expected = HMACSHA256.HashData(key, Encoding.ASCII.GetBytes(parts[0] + "." + parts[1]));
            if (!CryptographicOperations.FixedTimeEquals(signature, expected)) { reason = "bad signature"; return false; }

            try { payload = JsonSerializer.Deserialize<Payload>(FromB64(parts[1])); }
            catch (Exception ex) when (ex is FormatException or JsonException) { reason = "malformed payload"; return false; }
            if (payload is null || string.IsNullOrEmpty(payload.Nonce)) { reason = "malformed payload"; return false; }

            if (!string.Equals(payload.Method, method, StringComparison.OrdinalIgnoreCase) ||
                !string.Equals(payload.Path, NormalizePath(path), StringComparison.Ordinal))
            { reason = "made for another endpoint"; return false; }

            var age = now - DateTimeOffset.FromUnixTimeSeconds(payload.IssuedAt);
            if (age > MaxAge || age < -MaxAge) { reason = "expired"; return false; }

            reason = "";
            return true;
        }

        public static string NormalizePath(string path) => "/" + (path ?? "").Trim().Trim('/').ToLowerInvariant();

        private static string B64(byte[] b) => Convert.ToBase64String(b).TrimEnd('=').Replace('+', '-').Replace('/', '_');

        private static byte[] FromB64(string s)
        {
            s = s.Replace('-', '+').Replace('_', '/');
            return Convert.FromBase64String(s.PadRight(s.Length + (4 - s.Length % 4) % 4, '='));
        }
    }
}
