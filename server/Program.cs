using NotesApp.Server;
using NotesApp.Server.Notes;
using Ork.Models;
using Tide.Asgard.AspNetCore.Authentication;
using Tide.Asgard.AspNetCore.Authentication.SetupHelpers;
using Tide.Asgard.AspNetCore.Authentication.TokenExchange;
using Tide.Asgard.Core.PolicyHelpers;

var builder = WebApplication.CreateBuilder(args);

// The adapter config that scripts/init.sh exports from your TideCloak realm. It holds the realm's public key and
// the backend's enrollment token, so it is generated and never committed.
var adapter = Path.Combine(builder.Environment.ContentRootPath, "appsettings.Tide.json");
if (!File.Exists(adapter))
    throw new InvalidOperationException("server/appsettings.Tide.json is missing. Run ./scripts/init.sh first.");
builder.Configuration.AddJsonFile("appsettings.Tide.json", optional: false);

var realm = builder.Configuration["Keycloak:realm"] ?? throw new InvalidOperationException("Keycloak:realm is not set.");
var vendorId = builder.Configuration["Keycloak:vendorId"] ?? throw new InvalidOperationException("Keycloak:vendorId is not set.");
var publicClient = builder.Configuration["Notes:TideClient"] ?? "notes-web";

builder.Services.AddControllers();
builder.AddAsgard()
	.RequireTokenBinding(options => options.SupportBindings = Binding.DPoP); // only DPoP-bound tokens are accepted
builder.Services.AddScoped<TidecloakPolicyProvider>(); // keeps policies in TideCloak
builder.Services.AddSingleton<NotesStore>();
builder.Services.AddProblemDetails();

// Notes are locked under one policy, namespaced by realm because policy ids are global across realms.
// SimpleTagBasedDecryption: a caller needs the realm role _tide_notes.encrypt to lock and _tide_notes.decrypt to unlock.
var policy = new PolicyBuilder(vendorId, "SimpleTagBasedDecryption:1");
policy.BypassExplicitUserConsent(); // using the policy needs no explicit approval from other Tide users
policy.UseForEncyption();           // the policy may serve locking requests
policy.UseForDecryption();          // and unlocking requests
builder.Services.AddSingleton(new LockingPolicy($"{realm}:notes:lock", policy.BuildPolicy()));

var app = builder.Build();

app.UseExceptionHandler(); // required by Asgard, which reports its errors through it
app.UseDefaultFiles();     // the web client, built into wwwroot/
app.UseStaticFiles();
app.UseTide_over_DPoP(builder.Configuration, publicClient); // the public client the browser logs in with
app.UseAuthentication();
app.UseAuthorization();
app.MapControllers();
app.MapFallbackToFile("/auth/redirect", "index.html"); // the login callback lands here; the same app handles it

app.Run();
