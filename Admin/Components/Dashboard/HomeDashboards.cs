using System.Security.Claims;
using R = Admin.Auth.QpsRoles;

namespace Admin.Components.Dashboard;

/// <summary>
/// Which dashboard the home page ("/") shows, from the user's type and primary role (QpsRoles.PrimaryRole).
/// Every role gets LiveDashboard, which builds the role's dashboard from live data (LiveDashboards).
/// To give a role a completely different page, build a component and register it in Custom:
///     [R.QA] = typeof(QaDashboard),
/// It receives no parameters; read the user from the cascading AuthenticationState.
/// </summary>
public static class HomeDashboards
{
    public const string NoRole = "none";

    private static readonly Dictionary<string, Type> Custom = new()
    {
        // [R.QA] = typeof(QaDashboard),
    };

    public sealed record Choice(string Key, Type Component, IDictionary<string, object>? Parameters);

    public static Choice For(ClaimsPrincipal user)
    {
        var key = R.PrimaryRole(user) ?? NoRole;
        if (Custom.TryGetValue(key, out var type))
            return new(key, type, null);
        return new(key, typeof(LiveDashboard), new Dictionary<string, object> { [nameof(LiveDashboard.RoleKey)] = key });
    }
}
