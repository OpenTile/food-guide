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
WorkOS session-duration settings remain decisions for the iOS session-experience specification.
This document defines the behavior underneath those choices.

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

`applinks` is not required for the app-initiated `ASWebAuthenticationSession` callback. Add it only
if the downstream invitation-experience decision chooses universal-link return from an
email-started invitation.

The callback host also serves a no-store fallback page for browsers that reach the server rather
than the app. It ignores all query values and displays no code, state, or error detail. Application,
proxy, and hosting logs for that route must omit query strings because an unconsumed authorization
code can appear there.

## Implementation stages

Each stage is independently releasable to staging and must pass its verification boundary before
the next begins:

1. **Environment and callback**: add typed public configuration, WorkOS SDK integration, signed
   Associated Domains, AASA hosting, and the safe fallback page. Keep existing authentication in
   place until association is proven on an iOS 27 device build.
2. **Native session core**: add the feature-facing authentication client, provider adapter,
   actor-owned session manager, Keychain store, installation cleanup, and deterministic fakes.
3. **Sign-in**: integrate Hosted UI, PKCE state validation, code exchange, cancellation, and
   persist-before-publish behavior.
4. **Bun verifier and User boundary**: replace static bearer comparison with the WorkOS JWT
   verifier, JIT `(iss, sub)` mapping, and server-derived Entry ownership.
5. **Refresh and API transport**: add proactive refresh, coalescing, atomic rotation, failure
   classification, bearer attachment, and the one-time `401` replay.
6. **Logout and recovery**: add generation invalidation, pending remote logout, terminal cleanup,
   legacy-token removal, and private-cache clearing.
7. **Staging end to end**: repeat callback, sign-in, API, refresh rotation, expiry, revocation,
   cancellation, partial-failure, and logout checks without capturing credential material.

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
- Test failures and diagnostics contain no supplied token, code, verifier, state, or logout URL.

### Bun deterministic tests

- Locally signed fixtures for correct validation plus wrong algorithm, key, issuer, signature,
  `client_id`, time claims, missing `sub` or `sid`, and present `aud`.
- JWKS caching, unknown-key rotation, bounded fetch failure, and `503` availability behavior.
- Missing, malformed, expired, and invalid credentials share one `401` response.
- A rejected request never invokes a handler or mutates an Entry.
- `(iss, sub)` uniqueness, JIT creation, and cross-User create, list, and delete isolation.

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

Use only pass/fail assertions and non-sensitive claim-shape observations. Never save network
captures, console output, screenshots, or fixtures containing real authorization artifacts.

## Evidence and primary references

- [Native WorkOS research](https://github.com/OpenTile/food-guide/issues/19)
- [Bun JWT research](https://github.com/OpenTile/food-guide/issues/22)
- [Authenticated User boundary](https://github.com/OpenTile/food-guide/issues/21)
- [Adopted WorkOS decision](https://github.com/OpenTile/food-guide/issues/26)
- [Native boundary prototype resolution](https://github.com/OpenTile/food-guide/issues/29)
- [WorkOS iOS SDK](https://workos.com/docs/sdks/ios)
- [WorkOS sessions and logout](https://workos.com/docs/authkit/sessions)
- [WorkOS session resilience](https://workos.com/docs/authkit/session-resilience)
- [WorkOS session token claims](https://workos.com/docs/reference/authkit/session-tokens)
- [Apple authentication sessions](https://developer.apple.com/documentation/authenticationservices/aswebauthenticationsession)
- [Apple Keychain Services](https://developer.apple.com/documentation/security/keychain-services)
