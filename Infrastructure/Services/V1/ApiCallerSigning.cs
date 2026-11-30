using System.Text;
using Domain.Entities.Common;
using Domain.Security;
using Microsoft.Extensions.Configuration;
using MyNewEncDec;

namespace Infrastructure.Services.V1
{
    /// <summary>
    /// Portal side of CallerGuardMiddleware: signs each call to QPSApi (header X-QPS-Caller) with the key in
    /// ApiSecurity:CallerSigningKey (stored encoded, like the other secrets) and the user from CallerContext.
    /// Only calls to the QPSApi host are signed (the host of MasterApiSettings:Api_Url); SAP, HR and GST calls are not.
    /// </summary>
    public static class ApiCallerSigning
    {
        private static byte[]? _key;

        public static bool Enabled => _key is not null;

        public static void Configure(IConfiguration configuration)
        {
            var encoded = configuration["ApiSecurity:CallerSigningKey"];
            _key = string.IsNullOrWhiteSpace(encoded) ? null : Encoding.UTF8.GetBytes(new New_Enc_Dec().My_Decode(encoded));
        }

        public static void Sign(HttpRequestMessage request)
        {
            if (_key is null || request.RequestUri is null || !IsQpsApi(request.RequestUri)) return;
            request.Headers.Remove(CallerAssertion.HeaderName);
            request.Headers.Add(CallerAssertion.HeaderName,
                CallerAssertion.Create(_key, CallerContext.Current, request.Method.Method, request.RequestUri.AbsolutePath, DateTimeOffset.UtcNow));
        }

        private static bool IsQpsApi(Uri target)
        {
            if (!Uri.TryCreate(ApiMasterData.apiData?.Api_Url, UriKind.Absolute, out var api)) return false;
            return Uri.Compare(target, api, UriComponents.SchemeAndServer, UriFormat.Unescaped, StringComparison.OrdinalIgnoreCase) == 0;
        }
    }
}
