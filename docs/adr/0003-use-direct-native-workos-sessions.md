# Use direct native WorkOS sessions

Food Guide uses WorkOS AuthKit Hosted UI with a direct native session boundary. The iOS app
owns WorkOS access and refresh tokens, refresh rotation, bearer attachment, and WorkOS logout;
the Bun API verifies WorkOS access JWTs and never creates a separate Food Guide application
session. This preserves a single WorkOS session and avoids adding a second cookie or token
protocol after both boundaries were proven against staging.

The WorkOS iOS SDK supports Authorization Code with PKCE but does not currently expose public
refresh or logout helpers. Production will not wait for that surface or fork the SDK. It will
isolate the documented public refresh grant and logout URL behind a narrow native dependency,
which can later delegate to the SDK without changing feature code. The complete lifecycle
contract is specified in [Direct native WorkOS session lifecycle](../workos-session-lifecycle.md).

## Considered options

- **Wait for public refresh support in the WorkOS iOS SDK**: rejected because it leaves the
  implementation blocked on an external, unscheduled release.
- **Fork or vendor the WorkOS iOS SDK**: rejected because the documented public-client grant is
  sufficient and a fork would create unnecessary ownership.
- **Create a Bun-managed application session**: rejected because it duplicates WorkOS session
  state and moves refresh-token custody to the server without improving the selected native
  experience.

## Consequences

- Access and refresh tokens are secrets held only by the native app in the Keychain. Bun receives
  an access token only as an HTTPS bearer credential.
- Features depend on an authentication interface, not WorkOS token or endpoint details.
- Bun accepts the bounded revocation delay of locally verified access JWTs until their expiry.
- WorkOS SDK and API contract changes are contained at the native provider adapter and Bun JWT
  verifier boundaries.
