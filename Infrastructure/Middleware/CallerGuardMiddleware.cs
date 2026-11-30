using System.Collections.Concurrent;
using System.Net;
using System.Text;
using Domain.Security;
using Microsoft.AspNetCore.Http;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.Logging;
using MyNewEncDec;

namespace Infrastructure.Middleware
{
    /// <summary>
    /// QPSApi is called only by the portal's server, never by browsers. This keeps everyone else out, including a
    /// vendor who somehow obtained the API token:
    ///  1. the caller's address must be in ApiSecurity:AllowedCallers (IPs or CIDR ranges). When not configured,
    ///     only loopback and private (internal) addresses are allowed, so nothing from the internet gets in;
    ///  2. every request must carry a fresh X-QPS-Caller header signed with ApiSecurity:CallerSigningKey (stored
    ///     encoded, like JwtSettings:SecretKey). It names the user the portal acts for, is valid for this one
    ///     endpoint for two minutes and only once.
    /// Runs before StaticTokenMiddleware, which still checks the bearer token.
    /// </summary>
    public sealed class CallerGuardMiddleware
    {
        public const string CallerItemKey = "QpsCaller";

        private static readonly string[] InternalNetworks =
            ["127.0.0.0/8", "::1/128", "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "fc00::/7"];

        private readonly RequestDelegate _next;
        private readonly ILogger<CallerGuardMiddleware> _logger;
        private readonly IPNetwork[] _allowed;
        private readonly byte[]? _signingKey;
        private readonly TimeProvider _clock;
        private readonly ConcurrentDictionary<string, DateTimeOffset> _usedNonces = new();
        private DateTimeOffset _nextPurge;

        public CallerGuardMiddleware(RequestDelegate next, IConfiguration configuration, ILogger<CallerGuardMiddleware> logger, TimeProvider clock)
        {
            _next = next;
            _logger = logger;
            _clock = clock;

            var configured = configuration.GetSection("ApiSecurity:AllowedCallers").Get<string[]>() ?? [];
            _allowed = (configured.Length > 0 ? configured : InternalNetworks).Select(ParseNetwork).ToArray();
            if (configured.Length == 0)
                logger.LogWarning("ApiSecurity:AllowedCallers is not set: only loopback and private network addresses may call the API.");

            var encodedKey = configuration["ApiSecurity:CallerSigningKey"];
            if (!string.IsNullOrWhiteSpace(encodedKey))
            {
                var key = new New_Enc_Dec().My_Decode(encodedKey);
                if (key.Length < 32)
                    throw new InvalidOperationException("ApiSecurity:CallerSigningKey must be at least 32 characters.");
                _signingKey = Encoding.UTF8.GetBytes(key);
            }
            else
            {
                logger.LogWarning("ApiSecurity:CallerSigningKey is not set: requests are NOT checked for the portal's signature. " +
                                  "Set the same key in the API and the portal.");
            }
        }

        public async Task InvokeAsync(HttpContext context)
        {
            var remote = context.Connection.RemoteIpAddress;
            if (remote is null || !IsAllowed(remote))
            {
                _logger.LogWarning("API call refused: address {Address} is not an allowed caller ({Path})", remote, context.Request.Path);
                await Refuse(context, StatusCodes.Status403Forbidden, "Forbidden: this API only accepts calls from the QPS portal.");
                return;
            }

            if (_signingKey is not null)
            {
                var now = _clock.GetUtcNow();
                if (!CallerAssertion.TryVerify(_signingKey, context.Request.Headers[CallerAssertion.HeaderName],
                                               context.Request.Method, context.Request.Path, now, out var caller, out var reason))
                {
                    _logger.LogWarning("API call refused from {Address}: caller signature {Reason} ({Method} {Path})",
                                       remote, reason, context.Request.Method, context.Request.Path);
                    await Refuse(context, StatusCodes.Status401Unauthorized, "Unauthorized: the request is not signed by the QPS portal.");
                    return;
                }
                if (!UseNonce(caller!.Nonce, now))
                {
                    _logger.LogWarning("API call refused from {Address}: caller signature used twice ({Path})", remote, context.Request.Path);
                    await Refuse(context, StatusCodes.Status401Unauthorized, "Unauthorized: the request was already used.");
                    return;
                }
                context.Items[CallerItemKey] = new CallerIdentity(caller.UserCode, caller.AccountType);
                _logger.LogDebug("API call for {Type}:{User} {Method} {Path}", caller.AccountType, caller.UserCode, context.Request.Method, context.Request.Path);
                using (_logger.BeginScope(new Dictionary<string, object> { ["Caller"] = $"{caller.AccountType}:{caller.UserCode}" }))
                    await _next(context);
                return;
            }

            await _next(context);
        }

        private bool IsAllowed(IPAddress address)
        {
            if (address.IsIPv4MappedToIPv6) address = address.MapToIPv4();
            foreach (var network in _allowed)
                if (network.Contains(address)) return true;
            return false;
        }

        private bool UseNonce(string nonce, DateTimeOffset now)
        {
            if (now >= _nextPurge)
            {
                foreach (var (n, expires) in _usedNonces)
                    if (expires < now) _usedNonces.TryRemove(n, out _);
                _nextPurge = now.AddMinutes(1);
            }
            // kept a little longer than a signature lives, so an old signature cannot come back after the purge
            return _usedNonces.TryAdd(nonce, now + CallerAssertion.MaxAge + CallerAssertion.MaxAge);
        }

        private static IPNetwork ParseNetwork(string value)
        {
            value = value.Trim();
            if (!value.Contains('/'))
            {
                var ip = IPAddress.Parse(value);
                return new IPNetwork(ip, ip.AddressFamily == System.Net.Sockets.AddressFamily.InterNetwork ? 32 : 128);
            }
            return IPNetwork.Parse(value);
        }

        private static Task Refuse(HttpContext context, int status, string message)
        {
            context.Response.StatusCode = status;
            return context.Response.WriteAsync(message);
        }
    }
}
