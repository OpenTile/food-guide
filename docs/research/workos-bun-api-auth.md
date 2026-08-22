# Trusting WorkOS identities in the Bun API

Research captured on 2026-08-22 from official WorkOS documentation and source,
standards, and the `jose` project.

## Recommendation

Use AuthKit's User Management session tokens, not a separate WorkOS Connect OAuth
application, for the first-party Food Guide iOS app. The native app authenticates as
a public client with PKCE, receives a WorkOS access token and refresh token, and sends
only the access token to Food Guide as `Authorization: Bearer <access-token>`. WorkOS
documents the access token as a JWT that the backend validates on every request; the
refresh token is used to obtain replacement access tokens and does not belong in Food
Guide API requests ([native iOS flow](https://workos.com/blog/ios-sdk-authkit-sign-in-tutorial),
[sessions](https://workos.com/docs/authkit/sessions),
[bearer-token transport](https://www.rfc-editor.org/rfc/rfc6750.html#section-2.1)).

WorkOS Connect solves a different problem: allowing other first- or third-party
applications to access an AuthKit application's users and APIs. Its `/oauth2/jwks`,
standard `aud` claim, and introspection endpoint must not be mixed into the User
Management session-token design
([Connect overview and verification](https://workos.com/docs/authkit/connect/oauth)).

```text
iOS app                 WorkOS AuthKit                 Food Guide API
   |-- PKCE authorize ------>|                              |
   |<- code -----------------|                              |
   |-- code + verifier ------>|                              |
   |<- access JWT + rotating refresh token ----------------|
   |                                                       |
   |-- Authorization: Bearer <access JWT> ---------------->|
   |                                  verify JWT with JWKS; |
   |                                  use `sub` as identity |
```

The client ID is public configuration. No WorkOS API key or client secret is needed
to verify JWTs, and neither should be embedded in the iOS app. A server-side WorkOS API
key is needed only if Food Guide later calls privileged management APIs such as session
revocation or invitation management
([iOS SDK public-client guidance](https://github.com/workos/workos-ios#authkit-in-a-native-app)).

## Token contract at the API boundary

The current AuthKit session-token reference documents these relevant claims:

- `iss`: WorkOS issuer, `https://api.workos.com` by default; a custom auth domain
  changes it.
- `sub`: the authoritative WorkOS User ID, for example `user_...`.
- `client_id`: the WorkOS application that received the token.
- `sid`: the WorkOS session ID.
- `jti`: this token's identifier.
- `iat` and `exp`: issuance and expiration times.

See the [session-token schema and decoded example](https://workos.com/docs/reference/authkit/session-tokens)
and the [custom-domain issuer note](https://workos.com/docs/authkit/sessions#access-token).

Food Guide should keep its own internal `User` ID and a unique mapping from the WorkOS
identity (`iss`, `sub`) to that user. Every authenticated request carries the resulting
internal user ID into the domain/store layer, and every Entry read, create, and delete
is scoped by that ID. Email is mutable profile data and must not be an ownership key.
JWT subject values are only guaranteed to be unique in the issuer's namespace
([JWT `iss` and `sub`](https://www.rfc-editor.org/rfc/rfc7519.html#section-4.1)).

### Audience discrepancy that must be settled before implementation

The current [AuthKit session-token API reference](https://workos.com/docs/reference/authkit/session-tokens)
lists `client_id` but does **not** list an `aud` claim. In contrast, WorkOS's official
[JWKS verification guide](https://workos.com/blog/developers-guide-jwks#how-to-verify-a-jwt-against-a-jwks)
passes `audience: WORKOS_CLIENT_ID` to `jose`. These two official sources do not define
one unambiguous contract.

Before implementation, obtain one token from the intended WorkOS sandbox application
and confirm its protected header and claims. The shipped verifier must then:

1. require `client_id === WORKOS_CLIENT_ID` because that binding is in the documented
   User Management session-token schema;
2. require and validate `aud` if the real token contains it; and
3. preferably configure a stable Food Guide API audience through an AuthKit
   [JWT template](https://workos.com/docs/authkit/jwt-templates), then require that exact
   `aud` value.

Do not ship signature-only validation. JWT best current practice requires explicit
issuer and audience validation so a valid token issued for another context is rejected
([RFC 8725 sections 3.8-3.9](https://www.rfc-editor.org/rfc/rfc8725.html#section-3.8)).

## Hono verification boundary

Replace the current static-token comparison with one Hono authentication middleware
behind a narrow verifier interface. Its implementation should:

1. Accept exactly one bearer credential and cap the accepted header/token size. Return
   the same `401` response for missing, malformed, expired, and invalid credentials.
2. Verify the signature with the WorkOS JWKS at
   `https://api.workos.com/sso/jwks/<WORKOS_CLIENT_ID>` over HTTPS. Pin the asymmetric
   algorithm WorkOS uses (the official example uses `RS256`) rather than accepting the
   token's requested algorithm
   ([WorkOS JWKS example](https://workos.com/blog/developers-guide-jwks#how-to-verify-a-jwt-against-a-jwks),
   [RFC 8725 section 3.1](https://www.rfc-editor.org/rfc/rfc8725.html#section-3.1)).
3. Require the exact configured issuer, `exp`, `iat`, `sub`, `sid`, and `client_id`;
   validate the application/audience binding described above. `jose.jwtVerify` verifies
   the signature and registered time/issuer/audience claims when their expected values
   are supplied, but application-specific claims still need type and value checks.
4. Put a small immutable identity such as `{ workosUserId: sub, sessionId: sid }` in
   Hono context. Route handlers must not accept a user ID from request input as the
   authority for Entry ownership.
5. Fail closed if a key cannot be obtained or validation cannot complete. Log a
   redacted reason for operators, never the bearer token.

`jose.createRemoteJWKSet` fetches and caches the remote set and refreshes it on an
unknown `kid`; WorkOS publishes overlapping old and new keys during rotation. Construct
the remote set once per process, never fetch it per request, and never hard-code one
public key
([WorkOS key rotation](https://workos.com/blog/developers-guide-jwks#managing-jwks-with-workos)).
The application still owns timeouts, failure telemetry, and the chosen behavior during
a cold-start JWKS outage.

## Expiration, refresh, and revocation

The backend rejects an access token after `exp`. Session lifetime, access-token duration,
and inactivity timeout are configured in the WorkOS Dashboard; WorkOS recommends a short
access-token duration so session changes are reflected quickly
([session configuration](https://workos.com/docs/authkit/sessions#configuring-sessions)).

The native client owns refresh-token storage and rotation. AuthKit returns a new refresh
token on every refresh, retires the old one, and allows a 30-second replay grace period.
The WorkOS iOS SDK is explicitly “bring your own handling”: the app must preserve its
session on transient failures and clear it only for terminal `invalid_grant` failures
([session resilience](https://workos.com/docs/authkit/session-resilience)).

Local JWT verification is stateless, so it cannot by itself observe a dashboard logout,
session revocation, or user deletion before the already-issued access token expires.
Revocation makes future refresh fail, and WorkOS emits `session.revoked` and `user.deleted`
events that Food Guide may consume if immediate cutoff is required
([session revocation API](https://workos.com/docs/reference/authkit/session#revoke-session),
[event schemas](https://workos.com/docs/events#session-events)). Therefore the specification
must choose one of these policies:

- simple: short access-token TTL; accept the bounded delay until `exp`; or
- immediate: verify the JWT locally, then also reject locally denied `sid`/`sub` values
  maintained from authenticated, idempotently processed WorkOS events.

The simple policy is the smaller first release unless the threat model requires immediate
removal. The WorkOS Connect introspection endpoint is for Connect tokens and is not a
documented introspection mechanism for User Management session tokens.

## JavaScript, TypeScript, and Bun

The request path does not need `@workos-inc/node`. WorkOS itself recommends `jose` for
session JWT validation. `jose` is ESM, uses Web Crypto and `fetch`, and officially lists
Bun as a supported runtime; its remote JWKS implementation supplies the required key
cache and rotation behavior
([jose project](https://github.com/panva/jose),
[Bun algorithm support](https://github.com/panva/jose/issues/471)). This is the appropriate
dependency for the Bun 1.3+ / Hono API.

The official WorkOS JavaScript backend SDK is `@workos-inc/node`, but its documented
runtime requirement is Node.js 22.11 or newer and it does not claim Bun support
([workos-node requirements](https://github.com/workos/workos-node#requirements)). Do not
add it merely to validate access tokens. If a later server feature needs privileged
WorkOS APIs, first run a focused Bun compatibility spike against the exact SDK version;
direct HTTPS calls to the documented REST API remain the fallback.

## Responsibilities WorkOS does not remove

WorkOS owns credential authentication, hosted sign-in UI, session issuance, signing-key
custody and rotation, refresh-token invalidation, and dashboard session controls. Food
Guide still owns:

- exact issuer/application/audience configuration per environment;
- bearer parsing, JWT verification, key-cache outage behavior, rate limiting, safe logs,
  and monitoring;
- the local User mapping and authorization rule that every Entry operation is scoped to
  the authenticated User;
- TLS and normal API/network security;
- iOS Keychain storage, refresh serialization, sign-out cleanup, and retry behavior;
- user/session deletion semantics, data retention, and whether webhook-backed immediate
  revocation is required;
- tests using locally signed fixtures for wrong key, algorithm, issuer, client/audience,
  subject, expiry, and key rotation, plus one sandbox integration test against an actual
  WorkOS token.

## Decisions surfaced for the implementation specification

1. Confirm the live User Management token's `aud` and protected `alg`, then decide whether
   to add an explicit Food Guide API `aud` via a JWT template.
2. Choose the revocation policy: short-TTL bounded delay or webhook-fed immediate denylist.
3. Choose whether local Users are created on first valid request or synchronized from
   WorkOS user events; either approach must preserve the unique (`iss`, `sub`) mapping.
4. Decide whether management operations (inviting users, revoking sessions) remain manual
   in the WorkOS Dashboard or justify a server-side SDK/REST integration and API key.
