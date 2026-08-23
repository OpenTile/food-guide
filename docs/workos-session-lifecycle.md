# Direct native WorkOS session lifecycle

This document is the production contract for [ADR-0003](adr/0003-use-direct-native-workos-sessions.md).
It specifies the selected boundary; it does not implement authentication or copy the throwaway
prototype into production.

## Scope and invariants

- The minimum deployment target is iOS 27.
- WorkOS AuthKit Hosted UI performs authentication through Authorization Code with PKCE in
  `ASWebAuthenticationSession`.
- iOS owns the WorkOS access token, rotating refresh token, refresh coordination, bearer
  attachment, and WorkOS logout orchestration.
- Bun verifies every WorkOS access JWT locally. It creates no Food Guide application session,
  cookie, or refresh endpoint.
- Bun resolves the exact validated `(iss, sub)` pair to an Authentication Identity and then to
  the Food Guide User. Email and client-supplied User identifiers are never authority.
- A token, authorization code, PKCE verifier, invitation link, or logout URL must never appear in
  logs, analytics, crash reports, screenshots, repository files, issue comments, or errors.
- WorkOS client IDs, callback URLs, issuers, and JWKS URLs are environment-specific public
  configuration. API keys and client secrets belong in neither the app nor this flow.

The user-facing screens, invitation-completion experience, authentication methods, MFA, and
WorkOS session policy are fixed by the iOS session-experience decision and incorporated into the
implementation stages below.

## Boundaries

| Boundary | Responsibility |
| --- | --- |
| Feature-facing authentication client | Restore signed-in state, start or cancel sign-in, provide an authenticated API path, and sign out without exposing tokens. |
| WorkOS public-session client | Wrap the SDK's PKCE operations plus the documented public refresh grant and logout URL. This is the only native component that knows WorkOS request shapes. |
| Session store | Atomically load, replace, and delete Keychain credentials and the separate pending-logout marker. |
| Authenticated API client | Obtain a valid access token, attach one bearer header, and perform the single permitted refresh-and-replay cycle. |
| Bun authentication middleware | Parse the bearer credential, verify the JWT contract, resolve the User, and stop unauthorized requests before handlers run. |

These are narrow `@DependencyClient`-style seams consistent with ADR-0002. Feature state must not
read refresh tokens, construct WorkOS requests, decode identity claims, or manipulate Keychain
items directly.

## Sign-in and callback

1. Sign-in starts only from a signed-out state. Generate a fresh PKCE verifier and OAuth state in
   memory for one attempt.
2. Ask the WorkOS SDK for the Hosted UI authorization URL and open it in
   `ASWebAuthenticationSession` using the exact registered HTTPS callback matcher.
3. Accept only the configured scheme, host, path, and matching state. Reject duplicate query
   parameters, missing code or state, fragments, callback errors, and any mismatch.
4. Consume the authorization code once through the WorkOS SDK with the original verifier.
5. Encode the returned access and refresh tokens as one credential record and commit it to the
   Keychain before exposing an authenticated state or starting an API request.
6. Destroy the authorization code, verifier, state, and response objects after success or failure.

User cancellation is a normal signed-out result: cancel the browser session, destroy all
in-memory attempt material, and do not show a credential error. A callback validation or exchange
failure also leaves the app signed out but is reported as a recoverable authentication failure.
If code exchange succeeds and Keychain persistence fails, never publish the session. Record a
pending logout from the returned session identifier when possible and perform the logout cleanup
flow; report only a non-sensitive storage failure.

## Keychain custody

The credential record contains a schema version, the access token, and the refresh token. Store it
as one generic-password item with a stable service and account name, with
`kSecAttrAccessibleWhenUnlockedThisDeviceOnly` and synchronization disabled. Do not require
biometric interaction: Food Guide needs the credential while the unlocked app is making requests.

The access and refresh tokens must never be separate Keychain items. Sign-in and every successful
refresh replace the complete encoded record with one item-level update. Publish the replacement
to waiting callers only after that update succeeds. A failed update leaves the prior item intact;
while the process remains alive, retain the new response only inside the session manager and retry
the Keychain write before allowing requests. A crash between WorkOS rotation and local commit is
an irreducible failure window: on restart, try the still-stored refresh token once within WorkOS's
replay grace period, then treat `invalid_grant` as terminal.

The app may decode `exp` and `sid` from its access token only to schedule refresh and orchestrate
logout. Those unverified local values never establish identity or authorization.

Use a separate ThisDeviceOnly Keychain item for a pending logout identifier. It cannot authorize
an API request and must never be combined with the credential record. On first launch after a new
installation, an absent non-secret installation marker requires deletion of orphaned credential,
pending-logout, and legacy static-bearer Keychain items before normal restoration. Production
migration converts no legacy token into a WorkOS session.

## Refresh lifecycle

One actor-owned session manager serializes credential mutation. All callers share one in-flight
refresh task; no caller submits the same stored refresh token independently.

The WorkOS provider adapter sends an HTTPS `POST` to
`https://api.workos.com/user_management/authenticate` with a JSON body containing
`grant_type: "refresh_token"`, the environment's public `client_id`, and the stored
`refresh_token`. It sends an `Idempotency-Key` header and no API key or client secret. No other
component constructs or observes this request.

Refresh when the access token has no usable `exp` or is within 60 seconds of expiry. An API `401`
may force one refresh even when the local expiry suggests the token is current. All retries for one
logical refresh reuse the same idempotency key.

After a successful refresh:

1. Validate that both replacement tokens are non-empty and the access token has the scheduling
   claims needed by the client.
2. Atomically replace the complete Keychain credential record.
3. Replace the actor's in-memory generation.
4. Resume every waiting request with the same new access token.

Classify failures as follows:

| Failure | Behavior |
| --- | --- |
| `invalid_grant` | Terminal. Cancel waiting requests, delete credentials and in-memory copies, and transition to signed out. |
| Network loss, timeout, `429`, or `5xx` | Transient. Keep credentials and make at most three total attempts for the foreground operation. Honor `Retry-After` up to 30 seconds; otherwise use full-jitter exponential delays starting at 500 ms and capped at 5 seconds. |
| Other WorkOS `4xx` | Configuration or contract failure. Keep credentials, stop automatic retries, and surface a non-sensitive unavailable state for operator diagnosis. |
| Keychain read, write, or delete failure | Local security-storage failure. Do not substitute memory or ordinary file storage; block authenticated requests until persistence is restored or the session is deliberately cleared. |

Transient failure after the access token expires does not erase the refresh token or pretend the
User is signed out. The session is temporarily unavailable and can retry when connectivity returns.
There is no unbounded background retry loop.

## Bearer attachment and replay

Every protected Food Guide request obtains its token from the session manager immediately before
transport and sends exactly:

```text
Authorization: Bearer <WorkOS access token>
```

Never send the refresh token to Bun. Never place either token in a URL, body, cookie, diagnostic
description, or cache key. Redirects must not forward the authorization header to another origin.

If Bun returns `401`, the API client requests one forced refresh and replays the original request
once. This is safe for mutations only because authentication middleware must return before any
route handler or store operation runs. A second `401` is not retried and does not erase a freshly
rotated session; it is a server or environment contract failure unless refresh itself returned
`invalid_grant`.

## Bun JWT verification

Create one remote JWKS resolver per process and environment so keys are cached and an unknown
`kid` triggers a bounded refresh rather than a fetch on every request. The middleware must:

1. Accept exactly one case-insensitive Bearer scheme with one non-empty credential and reject an
   authorization header larger than 8 KiB before JWT parsing.
2. Pin `RS256`, verify the signature with the configured WorkOS JWKS, and allow at most 30 seconds
   of clock tolerance.
3. Require the exact configured issuer, a valid `iat` and `exp`, non-empty string `sub` and `sid`,
   and `client_id` equal to the configured WorkOS application client ID.
4. Require `aud` to be absent. The staging token used by the prototype had no `aud`; a future
   WorkOS token or JWT template that adds one is a contract change and must be configured,
   specified, and tested with one exact expected audience before acceptance.
5. Resolve only `(iss, sub)` to the Authentication Identity and Food Guide User, then place the
   internal User identifier in request context. Route input can never select ownership.
6. Return the same `401` body for missing, malformed, expired, or invalid credentials and never
   invoke the protected handler.

Failure to obtain signing keys during a cold start or key rotation is availability failure, not
proof of an invalid token: fail closed with `503` and a retryable response. Log only a coarse
reason category and correlation identifier. Never log the authorization header, JWT, claims,
WorkOS identifiers, or parser error containing credential material.

## Expiry, revocation, and User deletion

Bun rejects an access token after `exp`. Local verification cannot observe WorkOS logout, session
revocation, or User deletion before that point, so the first production version deliberately
accepts this bounded revocation delay and has no webhook-fed denylist. The configured access-token
lifetime therefore defines the maximum revocation window; the iOS session-experience decision
must keep it acceptably short.

Revocation or expiry prevents future refresh. When refresh returns `invalid_grant`, iOS performs
terminal local cleanup and requires authentication again.

Intentional User removal follows this order:

1. Permanently delete the WorkOS User, explicitly revoking active sessions first if deletion does
   not do so atomically, so no new access token can be issued.
2. Keep the Food Guide User and Entries in place for the configured access-token lifetime plus
   Bun's clock tolerance.
3. Delete the Food Guide User, Authentication Identity binding, and owned Entries together.

Waiting before step 3 prevents a still-valid token from recreating the User through just-in-time
provisioning. Reinvitation after deletion creates a new User with an empty log.

## Logout and partial failure

Logout is coordinated by the same actor as refresh so a late refresh response cannot restore a
cleared session. Starting logout invalidates the current credential generation and cancels or
discards all in-flight refresh results.

1. Read `sid` from the current access token and persist it as the pending-logout item.
2. Delete the credential item and all in-memory token copies. If deletion fails, do not start
   remote logout or claim local success.
3. Inside the provider adapter, build an HTTPS URL at
   `https://api.workos.com/user_management/sessions/logout` with only `session_id` and the exact
   registered `return_to` callback as query parameters. Open it in `ASWebAuthenticationSession`;
   never expose or log the resulting URL.
4. On the exact callback, delete the pending-logout item and complete logout.

If the browser is cancelled, the network fails, or the app terminates after step 2, the app stays
locally signed out and the pending marker survives. On launch, finish that WorkOS logout before
allowing another sign-in; this prevents Hosted UI from silently reusing the browser session the
User asked to end. Logout is idempotent when there are neither credentials nor a pending marker.

Terminal refresh cleanup deletes credentials, cancels queued authenticated requests, clears
in-memory User and Entry state, and returns to signed out. It does not delete the domain User or
Entries. Ordinary response caches containing private Entries are cleared on logout and terminal
cleanup even though they contain no token.

## HTTPS callback association

Each environment has one exact HTTPS callback registered in WorkOS. The signed app declares
`webcredentials:<callback-host>` in Associated Domains, and that host serves an Apple App Site
Association document whose `webcredentials.apps` contains the exact Team ID and bundle ID. The
AASA document must be available over HTTPS at the standard path without redirects and before the
build is tested. Staging may use developer-mode association; production must not.

`applinks` is not required for the app-initiated `ASWebAuthenticationSession` callback. Invitation
acceptance finishes in the browser and the User reopens Food Guide, so the initial implementation
does not add invitation universal links or the `applinks` entitlement.

The callback host also serves a no-store fallback page for browsers that reach the server rather
than the app. It ignores all query values and displays no code, state, or error detail. Application,
proxy, and hosting logs for that route must omit query strings because an unconsumed authorization
code can appear there.

## Implementation stages

Stages 1 through 7 are staging releases. Each has one concrete outcome and must pass its
verification boundary before the next begins. Stages 8 and 9 prepare and cut over production.
There is no dual-authentication stage.

### 1. Environment and callback

**Outcome:** a signed local iOS 27 staging build can safely receive the exact WorkOS HTTPS
callback while the existing shared-bearer path still serves the current app.

- Add typed public WorkOS configuration alongside the existing backend URL configuration.
- Add the WorkOS SDK and the signed `webcredentials` Associated Domain.
- Deploy the staging AASA document and no-store fallback page. The callback route and every proxy
  or hosting layer must omit query strings from logs.
- Keep the current app and server authentication behavior unchanged during this stage.

Verify the AASA response, redirect-free standard path, exact Team ID and bundle ID, callback
matching, mismatch rejection, fallback response, and log redaction. Finish with one signed-device
callback check. Do not retain a code, state, token, invitation link, or logout URL as evidence.

### 2. Native session core

**Outcome:** deterministic tests can restore and mutate a production-shaped native session
without exposing credentials to feature code or changing the current user-visible sign-in path.

- Add the feature-facing authentication client, WorkOS public-session adapter, actor-owned
  session manager, atomic Keychain credential store, pending-logout store, and deterministic
  fakes.
- Add the neutral restoration state and the internal distinctions between signed out,
  temporarily unavailable, configuration failure, secure-storage failure, and pending logout.
- Add the installation marker and orphan cleanup policy, including the legacy static-bearer
  Keychain item. Activation of the new app flow waits for stage 6.

Verify Keychain add, atomic replacement, restore, deletion, orphan cleanup, failure handling,
refresh coalescing primitives, and credential-free diagnostics with a controlled clock and
deterministic provider responses.

### 3. Sign-in

**Outcome:** an invited staging User can complete browser enrollment, reopen Food Guide, sign in
through Hosted UI, and reach authenticated native state only after the complete credential pair
is stored.

- Keep invitation acceptance in the ordinary browser. Do not add invitation universal links or
  the `applinks` entitlement. The User reopens Food Guide and explicitly taps **Sign in**.
- Integrate Hosted UI Authorization Code with PKCE, exact callback and state validation, code
  exchange, cancellation, and persist-before-publish behavior.
- Use Email + Password with MFA, Passkeys, and Magic Auth disabled in staging. WorkOS owns every
  credential, verification, recovery, enrollment, and future challenge screen.
- Present cancellation as ordinary signed out. Present callback, exchange, or persistence
  failure as **Could not sign in. Try again.** without technical details.

Verify callback and state mismatch, duplicate or missing parameters, cancellation, exchange
failure, Keychain failure, and successful restoration. A signed staging build must complete one
real invitation and sign-in path without recording authorization material.

### 4. Bun verifier and User-owned Entries

**Outcome:** the staging API accepts only a valid WorkOS access JWT and enforces one authenticated
User as the owner of every Entry in middleware, routes, stores, and Postgres.

- Add a new transactionally applied migration. Create `users`, discard all ownerless Entries,
  and recreate `entries` with non-null `user_id`, cascading deletion, `(user_id, id)` as the
  primary key, and an index beginning with `(user_id, eaten_at, id)`. Do not edit migration
  history, create a placeholder User, or backfill ownership.
- Add the narrow `AccessTokenVerifier`, `UserResolver`, and `AuthenticatedUser` boundaries. Keep
  raw credentials, claims, `sid`, and WorkOS identifiers out of Entry routes and stores.
- Resolve or create the User atomically by unique `(authentication_issuer,
  authentication_subject)`. Email is neither stored nor used as authority.
- Make every Entry insert, conflict lookup, list, and delete owner-scoped. A foreign Entry and a
  nonexistent Entry return the same `404`; credential failures return the same `401`; JWKS
  availability failures return `503`.
- Keep malformed Entry identifiers at `400`, successful owned deletion at `204`, and omit every
  route or store operation that could select, replace, or transfer an Entry owner.
- Remove static-bearer support from the staging server. Do not accept both credential types.

Verify the migration on both a legacy and fresh database, repeated migration as a no-op, schema
constraints, cascade, index shape, concurrent JIT creation, identity-pair uniqueness, and
cross-User isolation with Testcontainers. Verify JWT behavior with locally signed synthetic
fixtures, including JWKS caching and rotation. Rejected requests must invoke neither a handler,
User resolution when authentication failed, nor an Entry operation. Deploy the migration and
server change to staging as one coordinated release.

### 5. Refresh and authenticated API transport

**Outcome:** the staging app can use private Entry routes across access-token expiry and bounded
transient failures without losing the User's Draft or duplicating a request.

- Add proactive refresh, one actor-owned refresh task, atomic credential rotation, fixed retry
  limits, bearer attachment, redirect protection, and the single forced-refresh and replay cycle
  after `401`.
- Schedule from token `exp`; do not copy WorkOS session durations into native or server constants.
- After bounded transient failure, preserve the Draft and already visible Entries, block create,
  delete, and reload, and show **Food Guide is temporarily unavailable** with **Try again**.
- Treat `invalid_grant` as terminal. Treat other WorkOS `4xx`, provider-contract failure, and
  secure-storage failure as unavailable rather than signed out.

Verify refresh at the 60-second boundary, one refresh for concurrent callers, token rotation,
retry limits, `Retry-After`, offline-after-expiry behavior, one replay only, mutation safety, and
header stripping across origins. Staging checks must cover real rotation, concurrent calls, a
transient failure, and recovery without saving network captures.

### 6. Logout, recovery, and the complete iOS experience

**Outcome:** the new staging build has the complete Food Guide-owned session experience, removes
the manual shared-token flow, and cannot restore a session after local logout or terminal expiry.

- Make neutral restoration, canonical signed out, recoverable sign-in failure, session-ended,
  unavailable, **Signing out...**, and blocking **Finish signing out** states the app root.
- On logout, invalidate the credential generation, persist the pending identifier, clear local
  credentials and private presentation first, then open WorkOS logout. Do not ask for
  confirmation.
- Keep a cancelled or failed remote logout pending across relaunch. Block **Sign in** until the
  User explicitly finishes it.
- On terminal `invalid_grant`, clear credentials and private state, then show **Your session has
  ended. Sign in again.**
- Remove manual bearer-token entry, reads, and feature dependencies. Activate first-install
  deletion of the legacy static-bearer Keychain item and clear private caches during logout and
  terminal cleanup.

Verify that a late refresh cannot restore credentials after logout, local cleanup precedes the
browser, cancellation and relaunch preserve the pending marker, retry reaches the exact callback,
and successful logout requires credentials at the next sign-in. UI tests must prove that private
content never appears during restoration or after cleanup and that pending logout offers no
sign-in action.

### 7. Staging acceptance

**Outcome:** the complete candidate passes its cross-system contract against WorkOS staging and
the staging Bun and Postgres deployment.

- Use two invited staging Users. Prove atomic JIT mapping, private lists, independent creation of
  the same Entry UUID, privacy-preserving foreign deletion, cascade behavior, and isolation after
  relaunch and refresh.
- Repeat invitation completion, callback, sign-in, restoration, API calls, rotation, expiry,
  network loss, revocation, cancellation, partial logout, relaunch recovery, and final logout.
- Confirm staging still uses invitation-only enrollment, Email + Password, no MFA, a 5-minute
  access-token lifetime, a 2-day inactivity timeout, and a 365-day maximum session. The app and
  server must continue deriving behavior from JWT claims and refresh outcomes rather than these
  configured values.
- Confirm the token contract remains `RS256`, the configured issuer and `client_id`, non-empty
  `sub` and `sid`, and absent `aud` before promotion.

Run the complete native and Bun deterministic suites, the Testcontainers suite, and the signed
device scenario. Inspect only pass or fail results and non-sensitive claim shape. Scan generated
artifacts and logs for credential material before declaring the stage complete.

### 8. Production readiness

**Outcome:** WorkOS production, callback infrastructure, API configuration, and a signed local
Release build are ready for a hard cutover, while the deployed production API still uses the old
shared bearer.

- Recheck current WorkOS pricing and production requirements before enabling production.
- Configure the production Application for invite-only enrollment, application-wide invitations,
  Email + Password, disabled MFA, Passkeys, and Magic Auth, and the initial 5-minute, 2-day, and
  365-day session settings. Invitation-link possession remains sufficient. Keep WorkOS-hosted
  email and domains; a custom domain remains deferred.
- Register the exact production callback. Deploy and verify the production AASA and safe fallback
  route before testing the signed Release build.
- Configure the production issuer, JWKS URL, public client ID, and callback values in their proper
  app or platform locations. Store no API key, token, code, invitation link, or other credential
  in the repository, issue tracker, build settings, or app bundle.
- Create the minimum production invitation needed for the cutover smoke. Do not record its
  recipient or link.

Verify the dashboard policy, public configuration, callback association, fallback and logging
behavior, and signed Release callback. This stage does not deploy the new production schema or
API and does not expose a dual-authentication mode.

### 9. Production cutover and shared-token retirement

**Outcome:** production uses WorkOS-only authentication and User-owned Entries, and the shared
bearer credential no longer exists in server configuration or the current local iOS build.

- Treat this as a coordinated hard cutover. Existing production Entries are discarded. Old local
  builds stop working, and compatibility with the ownerless schema or shared bearer is not
  required.
- Deploy the tested migration and WorkOS-only Bun release together. If the cutover needs a repair,
  fix the new path forward. Do not restore shared authentication or invent a placeholder owner.
- Install the signed local Release build using production public configuration.
- Run one invited User through sign-in, create, list, delete, refresh, and logout. Confirm the
  legacy shared bearer receives `401` before deleting its platform setting.
- After the smoke passes, delete the now-unused production `BEARER_TOKEN` setting. It remains
  configured only during the smoke and is never accepted by the new server.

Verify production health, the recorded migration, one private Entry round trip, refresh, logout,
legacy-bearer rejection, and absence of credential material in application, proxy, and hosting
logs. The exhaustive two-User isolation matrix remains a staging gate and is not repeated in
production.

Do not merge or copy the prototype implementation wholesale. It used hard-coded staging
configuration, manual controls, prototype-only storage and errors, and evidence endpoints that are
not production boundaries.

## Verification boundaries

### Native deterministic tests

- Keychain add, atomic replacement, read, deletion, orphan cleanup, and failure paths.
- One refresh for many concurrent API callers and one credential generation published afterward.
- Refresh at the 60-second boundary using a controlled clock.
- Retry limits, jitter ranges, `Retry-After`, offline-after-expiry behavior, and terminal
  `invalid_grant` cleanup.
- A late refresh result cannot restore credentials after logout begins.
- One `401` refresh-and-replay, no second replay, and no token attached across origins.
- Sign-in and logout cancellation, state mismatch, callback mismatch, Keychain failure, and
  pending-logout restoration.
- Neutral restoration never exposes private content; terminal cleanup clears it.
- Transient unavailability preserves the Draft and visible Entries while blocking server-backed
  mutations and reloads.
- Pending remote logout blocks sign-in and survives cancellation, failure, and relaunch.
- Test failures and diagnostics contain no supplied token, code, verifier, state, or logout URL.

### Bun deterministic tests

- Locally signed fixtures for correct validation plus wrong algorithm, key, issuer, signature,
  `client_id`, time claims, missing `sub` or `sid`, and present `aud`.
- JWKS caching, unknown-key rotation, bounded fetch failure, and `503` availability behavior.
- Missing, malformed, expired, and invalid credentials share one `401` response.
- A rejected request never invokes a handler or mutates an Entry.
- Concurrent JIT creation returns one User; each distinct `(iss, sub)` pair resolves independently.
- Legacy migration discards ownerless Entries; fresh and repeated migration paths pass.
- User and Entry constraints, cascading deletion, and the owner-scoped query index exist.
- Two Users may reuse an Entry UUID; lists remain private; foreign and nonexistent deletion match;
  one User cannot delete the other User's same-ID Entry.
- `401` and `503` paths resolve no User and perform no Entry operation.

### Staging integration checks

- A signed local iOS 27 build captures the exact HTTPS callback through `webcredentials` and
  rejects a mismatched state or callback.
- The real token verifies as `RS256`, carries the configured `client_id`, and has no `aud` before
  the verifier is promoted.
- Refresh changes the access token, rotates the refresh token, and leaves one usable Keychain
  credential record.
- Concurrent protected calls cause one refresh; expiry, network loss, and revocation follow the
  specified state transitions.
- Bun receives the bearer header, derives the User from `(iss, sub)`, and prevents cross-User
  Entry access.
- Logout deletes local credentials before browser completion, survives cancellation and relaunch,
  reaches the exact WorkOS callback, and requires authentication on the next sign-in.
- Invitation acceptance finishes in the browser; reopening the app leaves the User on the
  canonical signed-out screen until they tap **Sign in**.
- Two invited Users can use the same Entry UUID without observing or changing each other's Entry.

Use only pass/fail assertions and non-sensitive claim-shape observations. Never save network
captures, console output, screenshots, or fixtures containing real authorization artifacts.

### Production cutover checks

- Production WorkOS policy and callback configuration match the reviewed production values.
- One invited User completes sign-in, create, list, delete, refresh, and logout from a signed local
  Release build.
- The previous shared bearer receives `401` before its dormant platform setting is deleted.
- The deployed migration is recorded, the health check passes, and no credential material appears
  in application, proxy, or hosting logs.

## Evidence and primary references

- [Native WorkOS research](https://github.com/OpenTile/food-guide/issues/19)
- [Bun JWT research](https://github.com/OpenTile/food-guide/issues/22)
- [WorkOS invite-only operations](https://github.com/OpenTile/food-guide/issues/23)
- [WorkOS staging provisioning](https://github.com/OpenTile/food-guide/issues/30)
- [Authenticated User boundary](https://github.com/OpenTile/food-guide/issues/21)
- [Adopted WorkOS decision](https://github.com/OpenTile/food-guide/issues/26)
- [Native boundary prototype resolution](https://github.com/OpenTile/food-guide/issues/29)
- [Direct native lifecycle decision](https://github.com/OpenTile/food-guide/issues/28)
- [iOS session experience](https://github.com/OpenTile/food-guide/issues/24)
- [Bun authorization and Entry isolation](https://github.com/OpenTile/food-guide/issues/20)
- [WorkOS iOS SDK](https://workos.com/docs/sdks/ios)
- [WorkOS sessions and logout](https://workos.com/docs/authkit/sessions)
- [WorkOS session resilience](https://workos.com/docs/authkit/session-resilience)
- [WorkOS session token claims](https://workos.com/docs/reference/authkit/session-tokens)
- [Apple authentication sessions](https://developer.apple.com/documentation/authenticationservices/aswebauthenticationsession)
- [Apple Keychain Services](https://developer.apple.com/documentation/security/keychain-services)
