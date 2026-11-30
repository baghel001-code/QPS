# Who can call QPSApi

QPSApi is called only by the portal's **server** (Admin). Browsers, vendors included, never talk to it. Three checks
keep everyone else out, in this order:

| Check | Where | Refused with |
|---|---|---|
| Caller address is in `ApiSecurity:AllowedCallers` (empty = loopback and private networks only) | `Infrastructure/Middleware/CallerGuardMiddleware.cs` | 403 |
| Request carries a fresh `X-QPS-Caller` signature from the portal (when `ApiSecurity:CallerSigningKey` is set) | same | 401 |
| `Authorization: Bearer <token>` matches `JwtSettings:SecretKey` | `Infrastructure/Middleware/StaticTokenMiddleware.cs` | 401 |

The signature (`Domain/Security/CallerAssertion.cs`) is an HMAC-SHA256 over: the user the portal acts for (employee,
vendor, or `system`), the HTTP method and path, the time and a one-time nonce. It is valid for **one endpoint**, for
**two minutes**, **once**. So a copied API token, or a request captured from the network, cannot be reused or pointed at
another endpoint. Each call's user is in the API log scope (`Caller`), at Debug level.

## Setting it up

1. Make a random key of at least 32 characters, and encode it the same way as `JwtSettings:SecretKey` (MyNewEncDec).
2. Put the encoded value in **both** files:
   - `QPSApi/appsettings.json` → `ApiSecurity:CallerSigningKey`
   - `Admin/appsettings.json` → `ApiSecurity:CallerSigningKey`
3. In `QPSApi/appsettings.json` → `ApiSecurity:AllowedCallers`, list the portal server's address (for example
   `["10.0.4.21"]` or `["10.0.4.0/24"]`). If the portal and the API run on the same server, leave it empty.
4. Restart both. The API logs a warning at start-up while the key or the caller list is not set.

Deploy the portal and the API together: once the API has a key, an older portal (that does not sign) is refused.

## Notes

- If QPSApi is ever published through a reverse proxy that is reachable from the internet, the proxy's address is
  what the API sees, so the address check no longer helps. The signature check still applies. Keep the API internal.
- The portal signs only calls to the QPSApi host (the host of `MasterApiSettings:Api_Url`). SAP, HR and GST calls are
  not signed.
- Rotating the key: change it in both files and restart both. Requests in flight during the switch fail once and can
  be retried.
