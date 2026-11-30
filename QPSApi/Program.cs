
using Domain.Entities.Common;
using Domain.Entities.Modals;
using Infrastructure;
using Infrastructure.Middleware;
using Infrastructure.ServicesConfiguration;
using Microsoft.AspNetCore.Authentication.JwtBearer;
using Microsoft.AspNetCore.Diagnostics;
using Microsoft.IdentityModel.Tokens;
using Microsoft.OpenApi.Models;
using MyNewEncDec;
using Serilog;
using Serilog.Core;
using Serilog.Events;
using System.Text;

Log.Logger = new LoggerConfiguration().WriteTo.Console().CreateBootstrapLogger(); // catches startup errors


var builder = WebApplication.CreateBuilder(args);
builder.Host.UseSerilog();
var levelSwitch = new LoggingLevelSwitch(LogEventLevel.Information);
builder.Services.AddSingleton(levelSwitch);
// Configure services
builder.Services.AddControllers()
    .AddJsonOptions(options =>
    {
        // Set the PropertyNamingPolicy to 'null' to preserve the PascalCase of C# properties
        options.JsonSerializerOptions.PropertyNamingPolicy = null;  // Preserve the original casing (PascalCase)

        // Alternatively, use JsonNamingPolicy.CamelCase if you want camelCase naming convention
        // options.JsonSerializerOptions.PropertyNamingPolicy = JsonNamingPolicy.CamelCase; // Use camelCase for JSON responses
    });

builder.Services.AddHttpClient();

// JWT configuration (adjust these settings as needed)
var jwtSettings = builder.Configuration.GetSection("JwtSettings");
string secretKey = jwtSettings["SecretKey"]!; // This should be in your configuration
New_Enc_Dec _Enc_Dec = new();
secretKey = _Enc_Dec.My_Decode(secretKey);

builder.Services.AddAuthentication(options =>
{
    options.DefaultAuthenticateScheme = JwtBearerDefaults.AuthenticationScheme;
    options.DefaultChallengeScheme = JwtBearerDefaults.AuthenticationScheme;
})
.AddJwtBearer(options =>
{
    options.RequireHttpsMetadata = false; // Set to true in production for HTTPS
    options.TokenValidationParameters = new TokenValidationParameters
    {
        ValidateIssuer = false,
        ValidateAudience = false,
        ValidateLifetime = true,
        ValidateIssuerSigningKey = false,
        ValidIssuer = jwtSettings["Issuer"],
        ValidAudience = jwtSettings["Audience"],
        IssuerSigningKey = new SymmetricSecurityKey(Encoding.UTF8.GetBytes(secretKey))
    };
});

// Register New_Enc_Dec (assuming it has its own constructor, you can add it like so)
builder.Services.AddSingleton<New_Enc_Dec>();
ConfigurationInitializer.InitializeApiSettings(builder.Configuration);
// Read ProxyValue from appsettings.json
int useProxyValue = builder.Configuration.GetValue<int>("AppConfigurationSettings:ProxyValue");
string logFilePath = builder.Configuration.GetValue<string>("ErrorLoggingSettings:LogFilePath")!;
builder.Services.AddInfrastructure(useProxyValue, logFilePath!, levelSwitch);
// ?? Add file logging to built-in ILogger
builder.Services.Configure<BasePathOptions>(builder.Configuration.GetSection(BasePathOptions.SectionName));
// Add services to the container.

builder.Services.AddControllers();
// Learn more about configuring Swagger/OpenAPI at https://aka.ms/aspnetcore/swashbuckle
builder.Services.AddEndpointsApiExplorer();
builder.Services.AddSwaggerGen(options =>
{
    options.AddSecurityDefinition("Bearer", new OpenApiSecurityScheme
    {
        Type = SecuritySchemeType.Http,
        Scheme = "bearer",
        BearerFormat = "JWT",
        In = ParameterLocation.Header,
        Description = "Enter your Bearer token in the format **'Bearer {your token}'**"
    });

    options.AddSecurityRequirement(new OpenApiSecurityRequirement
    {
        {
            new OpenApiSecurityScheme
            {
                Reference = new OpenApiReference
                {
                    Type = ReferenceType.SecurityScheme,
                    Id = "Bearer"
                }
            },
            new string[] { }
        }
    });
    // ?? This adds 401 and 403 automatically for all [Authorize] endpoints
    options.OperationFilter<AddAuthErrorResponsesOperationFilter>();
});
// Bind CORS settings from configuration
//builder.Services.Configure<CorsSettings>(builder.Configuration.GetSection("Cors"));
builder.Services.AddCors(options =>
{
    var corsSettings = builder.Configuration.GetSection("Cors").Get<CorsSettings>();

    options.AddPolicy("AllowBlazorApp", policy =>
        policy.WithOrigins(corsSettings!.AllowBlazorApp)
              .AllowAnyHeader()
              .AllowAnyMethod());
});
builder.Services.AddSingleton(TimeProvider.System);
var app = builder.Build();
// Any exception a controller does not handle is logged and answered with the portal's error format
// ({responseCode, responseMessage}); before, the caller got an empty 500 and nothing explained what failed.
// The exception text stays in the log (it can contain SQL or paths); the caller gets a reference to find it.
app.UseExceptionHandler(errorApp => errorApp.Run(async context =>
{
    var error = context.Features.Get<IExceptionHandlerPathFeature>();
    context.RequestServices.GetRequiredService<ILoggerFactory>().CreateLogger("QPSApi.UnhandledError")
        .LogError(error?.Error, "Unhandled error on {Path} (reference {Reference})", error?.Path, context.TraceIdentifier);
    // a business rule from a stored procedure (RAISERROR, number 50000) or a missing / invalid value is the caller's
    // problem and its text is meant for the user; anything else is a server fault and its details stay in the log
    var sqlRule = FindSqlException(error?.Error) is { Number: 50000 } rule ? rule.Message : null;
    var badInput = error?.Error is ArgumentException or FormatException;
    context.Response.StatusCode = sqlRule != null || badInput ? StatusCodes.Status400BadRequest : StatusCodes.Status500InternalServerError;
    await context.Response.WriteAsJsonAsync(new
    {
        responseCode = context.Response.StatusCode,
        responseMessage = sqlRule ?? (badInput ? error!.Error.Message : $"The server could not complete the request. Reference: {context.TraceIdentifier}"),
    });
}));
app.Use(async (context, next) =>
{
    var origin = context.Request.Headers["Origin"].ToString();

    // allowed browser origins come from appsettings Cors:AllowBlazorApp (was one hard-coded localhost address)
    var allowedOrigins = app.Configuration.GetSection("Cors:AllowBlazorApp").Get<string[]>() ?? Array.Empty<string>();
    if (!string.IsNullOrEmpty(origin) && !allowedOrigins.Contains(origin, StringComparer.OrdinalIgnoreCase))
    {
        context.Response.StatusCode = StatusCodes.Status403Forbidden;
        await context.Response.WriteAsync("Origin not allowed");
        return;
    }

    await next();
});
// Enable CORS
//var corsSettings = app.Services.GetRequiredService<IOptions<CorsSettings>>().Value;

//app.UseCors(options =>
//{
//    options.WithOrigins(corsSettings.AllowBlazorApp)
//           .AllowAnyHeader()
//           .AllowAnyMethod();
//});
app.UseCors("AllowBlazorApp");

// Configure the HTTP request pipeline.
if (app.Environment.IsDevelopment())
{
    app.UseSwagger();
    app.UseSwaggerUI();
}

// Only the portal's server may call the API: allowed addresses + a fresh request signature (CallerGuardMiddleware),
// then the bearer token (StaticTokenMiddleware). Both run before UseAuthorization and MapControllers.
app.UseMiddleware<CallerGuardMiddleware>();
app.UseMiddleware<StaticTokenMiddleware>(); // Register the middleware
app.UseAuthentication(); // This enables JWT authentication
app.UseAuthorization(); // This ensures endpoints require authorization
app.MapControllers();
app.Lifetime.ApplicationStopped.Register(Log.CloseAndFlush);
app.Run();

static System.Data.SqlClient.SqlException? FindSqlException(Exception? ex)
{
    for (; ex != null; ex = ex.InnerException)
        if (ex is System.Data.SqlClient.SqlException sql) return sql;
    return null;
}
