using System.Net;
using System.Text;
using Domain.Security;
using Infrastructure.Middleware;
using Microsoft.AspNetCore.Http;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.Logging.Abstractions;
using MyNewEncDec;
using QPS.Tests.Platform;

namespace QPS.Tests.Api
{
    /// <summary>
    /// QPSApi accepts only the portal: allowed addresses plus a fresh request signature (CallerGuardMiddleware),
    /// so a vendor cannot call it directly even with the API token.
    /// </summary>
    public class CallerGuardTests
    {
        private const string Key = "test-signing-key-0123456789-abcdefghij";
        private static readonly byte[] KeyBytes = Encoding.UTF8.GetBytes(Key);
        private static readonly CallerIdentity Vendor = new("V0001", CallerIdentity.Vendor);
        private readonly FakeClock _clock = new();

        private CallerGuardMiddleware Guard(out Func<bool> reached, string[]? allowed = null, bool withKey = true)
        {
            var settings = new Dictionary<string, string?>();
            if (withKey) settings["ApiSecurity:CallerSigningKey"] = new New_Enc_Dec().My_Encode(Key);
            for (var i = 0; i < (allowed?.Length ?? 0); i++) settings[$"ApiSecurity:AllowedCallers:{i}"] = allowed![i];
            var config = new ConfigurationBuilder().AddInMemoryCollection(settings).Build();
            var hit = false;
            reached = () => hit;
            return new CallerGuardMiddleware(_ => { hit = true; return Task.CompletedTask; }, config,
                                             NullLogger<CallerGuardMiddleware>.Instance, _clock);
        }

        private static DefaultHttpContext Request(string ip, string path = "/api/v1/GetAllApi", string method = "POST", string? caller = null)
        {
            var ctx = new DefaultHttpContext();
            ctx.Connection.RemoteIpAddress = IPAddress.Parse(ip);
            ctx.Request.Path = path;
            ctx.Request.Method = method;
            if (caller != null) ctx.Request.Headers[CallerAssertion.HeaderName] = caller;
            ctx.Response.Body = new MemoryStream();
            return ctx;
        }

        private string Sign(string path = "/api/v1/GetAllApi", string method = "POST", DateTimeOffset? at = null) =>
            CallerAssertion.Create(KeyBytes, Vendor, method, path, at ?? _clock.GetUtcNow());

        [Theory]
        [InlineData("127.0.0.1")]
        [InlineData("::1")]
        [InlineData("10.20.30.40")]
        [InlineData("172.16.5.5")]
        [InlineData("192.168.1.10")]
        [InlineData("::ffff:192.168.1.10")]
        public async Task Internal_addresses_with_a_valid_signature_get_through(string ip)
        {
            var guard = Guard(out var reached);
            var ctx = Request(ip, caller: Sign());
            await guard.InvokeAsync(ctx);
            Assert.True(reached());
            Assert.Equal(Vendor, ctx.Items[CallerGuardMiddleware.CallerItemKey]);
        }

        [Theory]
        [InlineData("8.8.8.8")]
        [InlineData("49.36.10.20")]
        [InlineData("2001:4860:4860::8888")]
        public async Task Internet_addresses_are_refused_even_with_a_valid_signature(string ip)
        {
            var guard = Guard(out var reached);
            var ctx = Request(ip, caller: Sign());
            await guard.InvokeAsync(ctx);
            Assert.False(reached());
            Assert.Equal(StatusCodes.Status403Forbidden, ctx.Response.StatusCode);
        }

        [Fact]
        public async Task A_configured_caller_list_replaces_the_default()
        {
            var guard = Guard(out var reached, allowed: ["10.1.2.3", "203.0.113.0/24"]);
            var ok = Request("203.0.113.7", caller: Sign());
            await guard.InvokeAsync(ok);
            Assert.True(reached());

            var other = Request("10.1.2.4", caller: Sign());
            await Guard(out var reached2, allowed: ["10.1.2.3"]).InvokeAsync(other);
            Assert.False(reached2());
            Assert.Equal(StatusCodes.Status403Forbidden, other.Response.StatusCode);
        }

        [Fact]
        public async Task The_api_token_alone_is_not_enough()
        {
            var guard = Guard(out var reached);
            var ctx = Request("127.0.0.1");
            ctx.Request.Headers.Authorization = "Bearer whatever-the-token-is";
            await guard.InvokeAsync(ctx);
            Assert.False(reached());
            Assert.Equal(StatusCodes.Status401Unauthorized, ctx.Response.StatusCode);
        }

        [Fact]
        public async Task A_signature_works_once()
        {
            var guard = Guard(out var reached);
            var header = Sign();
            await guard.InvokeAsync(Request("127.0.0.1", caller: header));
            Assert.True(reached());

            var replay = Request("127.0.0.1", caller: header);
            await Guard(out _).InvokeAsync(Request("127.0.0.1", caller: Sign()));   // another guard instance is unaffected
            await guard.InvokeAsync(replay);
            Assert.Equal(StatusCodes.Status401Unauthorized, replay.Response.StatusCode);
        }

        [Theory]
        [InlineData("/api/v1/GetAllUsers", "POST")]   // signed for another endpoint
        [InlineData("/api/v1/GetAllApi", "GET")]      // signed for another method
        public async Task A_signature_is_only_valid_for_its_endpoint(string signedPath, string signedMethod)
        {
            var guard = Guard(out var reached);
            var ctx = Request("127.0.0.1", caller: Sign(signedPath, signedMethod));
            await guard.InvokeAsync(ctx);
            Assert.False(reached());
            Assert.Equal(StatusCodes.Status401Unauthorized, ctx.Response.StatusCode);
        }

        [Fact]
        public async Task An_old_signature_is_refused()
        {
            var guard = Guard(out var reached);
            var ctx = Request("127.0.0.1", caller: Sign(at: _clock.GetUtcNow().AddMinutes(-3)));
            await guard.InvokeAsync(ctx);
            Assert.False(reached());
        }

        [Fact]
        public async Task A_signature_made_with_another_key_or_changed_is_refused()
        {
            var forged = CallerAssertion.Create(Encoding.UTF8.GetBytes("someone-elses-key-0123456789-abcdefgh"), Vendor, "POST", "/api/v1/GetAllApi", _clock.GetUtcNow());
            var guard = Guard(out var reached);
            await guard.InvokeAsync(Request("127.0.0.1", caller: forged));
            Assert.False(reached());

            // change the user inside a genuine signature: the HMAC no longer matches
            var parts = Sign().Split('.');
            var json = Encoding.UTF8.GetString(Convert.FromBase64String(parts[1].Replace('-', '+').Replace('_', '/').PadRight((parts[1].Length + 3) / 4 * 4, '=')));
            var changed = Convert.ToBase64String(Encoding.UTF8.GetBytes(json.Replace("V0001", "E1001"))).TrimEnd('=').Replace('+', '-').Replace('/', '_');
            await guard.InvokeAsync(Request("127.0.0.1", caller: $"{parts[0]}.{changed}.{parts[2]}"));
            Assert.False(reached());
        }

        [Fact]
        public async Task Without_a_signing_key_only_the_address_is_checked()
        {
            var guard = Guard(out var reached, withKey: false);
            await guard.InvokeAsync(Request("127.0.0.1"));
            Assert.True(reached());

            var outside = Request("8.8.8.8");
            await Guard(out var reached2, withKey: false).InvokeAsync(outside);
            Assert.False(reached2());
        }

        [Fact]
        public void A_short_signing_key_is_rejected_at_start_up()
        {
            var config = new ConfigurationBuilder().AddInMemoryCollection(new Dictionary<string, string?>
            {
                ["ApiSecurity:CallerSigningKey"] = new New_Enc_Dec().My_Encode("too-short"),
            }).Build();
            Assert.Throws<InvalidOperationException>(() =>
                new CallerGuardMiddleware(_ => Task.CompletedTask, config, NullLogger<CallerGuardMiddleware>.Instance, _clock));
        }

        [Fact]
        public void Paths_are_compared_case_insensitively_and_without_trailing_slash()
        {
            var header = Sign("/API/v1/GetAllApi/");
            Assert.True(CallerAssertion.TryVerify(KeyBytes, header, "post", "/api/v1/getallapi", _clock.GetUtcNow(), out var p, out _));
            Assert.Equal("V0001", p!.UserCode);
        }
    }
}
