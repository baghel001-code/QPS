using System.Security.Claims;
using Domain.Security;
using Microsoft.AspNetCore.Components.Authorization;
using Microsoft.AspNetCore.Components.Server.Circuits;

namespace Admin.Auth;

/// <summary>
/// Tells the API client (a singleton) which user it is calling QPSApi for, so each request can be signed for that user
/// (CallerContext / X-QPS-Caller). Set per HTTP request (UseApiCallerContext) and per circuit event (CallerCircuitHandler).
/// </summary>
public static class ApiCallerContext
{
    public static CallerIdentity FromPrincipal(ClaimsPrincipal? user)
    {
        if (user?.Identity?.IsAuthenticated != true) return CallerIdentity.System;
        var code = user.FindFirst(ClaimTypes.NameIdentifier)?.Value ?? user.Identity.Name ?? "";
        var type = user.FindFirst(AuthClaimTypes.AccountType)?.Value;
        return new CallerIdentity(code, type == CallerIdentity.Vendor ? CallerIdentity.Vendor : CallerIdentity.Employee);
    }

    /// <summary>HTTP requests (prerendering, sign-in endpoints): the request's user.</summary>
    public static IApplicationBuilder UseApiCallerContext(this IApplicationBuilder app) =>
        app.Use(async (context, next) =>
        {
            using (CallerContext.Use(FromPrincipal(context.User)))
                await next(context);
        });
}

/// <summary>Interactive circuits: every event, JS call and navigation runs with the circuit's signed-in user.</summary>
public sealed class CallerCircuitHandler(AuthenticationStateProvider authState) : CircuitHandler
{
    public override Func<CircuitInboundActivityContext, Task> CreateInboundActivityHandler(Func<CircuitInboundActivityContext, Task> next) =>
        async context =>
        {
            var user = (await authState.GetAuthenticationStateAsync()).User;
            using (CallerContext.Use(ApiCallerContext.FromPrincipal(user)))
                await next(context);
        };
}
