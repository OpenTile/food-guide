# WorkOS AuthKit for native iOS

## Decision summary

Use **WorkOS AuthKit with its Hosted UI** as the identity provider for Food Guide. Model the product as a simple B2C application: users belong directly to the application, with no WorkOS Organization. WorkOS explicitly supports this flat-user model and recommends keeping an application-side user record linked to the WorkOS user when application data needs an owner ([modeling guide](https://workos.com/docs/authkit/modeling-your-app#simple-b2c-model)).

Do not use standalone SSO, Organizations, roles, or FGA for this requirement. They solve enterprise tenancy or authorization; they are not needed to establish a personal identity for each Entry. AuthKit authenticates the person, while Food Guide must still authorize access to Entries by that identity.

## Native iOS support and UI

WorkOS now publishes an [official Swift SDK](https://workos.com/docs/sdks/ios) through Swift Package Manager. The current release is [v0.5.0](https://github.com/workos/workos-ios/releases/tag/v0.5.0) and requires iOS 16+, Xcode 26+, and Swift 6.2. Its `PublicClient` is intended for native apps: it needs only a client ID, creates an authorization URL with PKCE, exchanges the resulting code without a client secret, and exposes the environment JWKS ([released source](https://github.com/workos/workos-ios/blob/v0.5.0/Sources/WorkOS/Helpers/PublicClient.swift)). A WorkOS API key must never be embedded in the app ([iOS SDK guide](https://workos.com/docs/sdks/ios#authkit-in-a-native-app)).

The recommended user experience is not a native credential form owned by Food Guide:

1. Food Guide presents its own signed-out shell and **Sign in** action.
2. The app asks `PublicClient` for an AuthKit authorization URL with PKCE and opens it using `ASWebAuthenticationSession`.
3. The system browser session displays WorkOS's hosted sign-in, signup, password-reset, email-verification, and configured social-login screens. WorkOS owns the form behavior and edge cases ([Hosted UI](https://workos.com/docs/authkit/hosted-ui)).
4. WorkOS redirects to the registered callback with an authorization code and the original state. The app must compare state, retain the PKCE verifier until completion, and exchange the code for the WorkOS User plus access and refresh tokens ([authorization endpoint](https://workos.com/docs/reference/authkit/authentication/get-authorization-url), [Swift quickstart](https://workos.com/docs/sdks/ios#authkit-in-a-native-app)).

`ASWebAuthenticationSession` is the correct presentation API: Apple describes it as an OS-controlled browser session for third-party web authentication that returns the matching callback only to the initiating session ([Apple documentation](https://developer.apple.com/documentation/authenticationservices/aswebauthenticationsession)). This also follows the native-app OAuth requirement to use an external user agent rather than an app-controlled web view ([RFC 8252, sections 4 and 6](https://datatracker.ietf.org/doc/html/rfc8252#section-4)).

This is an OAuth 2.0 Authorization Code flow with PKCE, not a generic OIDC client integration. WorkOS documents the code, access token, refresh token, and User object, but not OIDC discovery or an ID token. Food Guide should integrate with the WorkOS SDK/API contract rather than introduce an OIDC library ([authorization endpoint](https://workos.com/docs/reference/authkit/authentication/get-authorization-url), [`AuthenticateResponse`](https://github.com/workos/workos-ios/blob/v0.5.0/Sources/WorkOS/Models/AuthenticateResponse.swift)). PKCE is mandatory for a public native client because the app cannot keep a client secret ([RFC 8252, section 6](https://datatracker.ietf.org/doc/html/rfc8252#section-6), [RFC 7636](https://datatracker.ietf.org/doc/html/rfc7636)).

## Redirects and local builds

Every callback must match a redirect URI registered for the WorkOS Application (WorkOS also documents narrowly constrained wildcard forms). WorkOS requires HTTPS in production, permits HTTP/localhost in staging, and documents `http://127.0.0.1` as the only production HTTP exception for native clients ([redirect rules](https://workos.com/docs/reference/authkit/authentication/get-authorization-url#redirect-uri)). Those published rules do not allow a custom application URL scheme in production, so the specification should use an HTTPS callback rather than assume `foodguide://...` is accepted.

For an app-initiated sign-in, a fixed registered HTTPS callback can be matched directly by `ASWebAuthenticationSession.Callback.https(host:path:)`; Apple added that matcher in iOS 17.4 ([callback API](https://developer.apple.com/documentation/authenticationservices/aswebauthenticationsession/callback)). The WorkOS Swift quickstart likewise demonstrates an HTTPS callback with `ASWebAuthenticationSession` ([iOS SDK guide](https://workos.com/docs/sdks/ios#authkit-in-a-native-app)). This path does not require changing distribution from local builds, but the exact callback URI and dashboard configuration should be proven in a small integration prototype.

An invitation starts from Mail or a normal browser, not from an already-running `ASWebAuthenticationSession`. Therefore an HTTPS redirect cannot automatically reopen the local app unless Food Guide also provisions a universal link and associated domain ([Apple associated-domain documentation](https://developer.apple.com/documentation/xcode/supporting-associated-domains)). The lower-cost first version is: finish invitation acceptance in the browser, show a simple completion page, then ask the user to open Food Guide and sign in. A seamless return-to-app invitation flow is a separate UX decision.

## Invite-only enrollment

Disable public signup in the WorkOS dashboard and issue **application-wide invitations** manually from the dashboard. WorkOS can send the email, and a valid invitation temporarily enables registration in Hosted UI even while general signup is disabled ([invitations](https://workos.com/docs/authkit/invitations#application-wide-invitations), [invite-only guide](https://workos.com/docs/authkit/invite-only-signup)). No Food Guide invitation UI or privileged invitation endpoint is needed for the initial release. Dashboard-created invitations use the environment's default Application, so the iOS client should be that default Application ([Applications](https://workos.com/docs/authkit/applications#invitations)).

There is one important constraint: WorkOS says an application-wide invitation without an Organization may be accepted using an email address different from the address invited ([email used to accept an invite](https://workos.com/docs/authkit/invitations#email-address-used-to-accept-an-invite)). Thus this model controls possession of an invitation link, but does not strictly bind admission to the intended email address. Decide whether that is acceptable before locking the enrollment specification; adding an Organization only to obtain stricter invitation semantics would otherwise conflict with the desired personal-account model.

## Login, renewal, and logout

On successful exchange, WorkOS returns a JWT access token and a rotating refresh token. The API must validate the access token on every request with the application's WorkOS JWKS and use `sub` as the authenticated WorkOS user ID; `sid` identifies the WorkOS session ([sessions](https://workos.com/docs/authkit/sessions#access-token)). Session maximum length, access-token duration, and inactivity timeout are dashboard settings ([session configuration](https://workos.com/docs/authkit/sessions#configuring-sessions)).

The refresh token is a long-lived secret and should be kept in the iOS Keychain; Apple describes Keychain Services as encrypted storage for small secrets ([Keychain Services](https://developer.apple.com/documentation/security/keychain-services)). On refresh, WorkOS rotates the token. The app must persist the replacement before discarding the previous value, retry transient network/429/5xx failures, and require sign-in again only for terminal `invalid_grant`; WorkOS provides a 30-second replay grace window for concurrent retries ([session resilience](https://workos.com/docs/authkit/session-resilience)).

The released Swift API has a material lifecycle gap. `PublicClient` exposes PKCE sign-in/code exchange and JWKS, but no public refresh-token or logout helper ([v0.5.0 `PublicClient`](https://github.com/workos/workos-ios/blob/v0.5.0/Sources/WorkOS/Helpers/PublicClient.swift)). Although WorkOS's general session guide describes refresh rotation and browser logout, its ready-made automatic handling is for web framework SDKs; the iOS row is explicitly bring-your-own handling ([session resilience SDK table](https://workos.com/docs/authkit/session-resilience#handling-a-failed-refresh), [signing out](https://workos.com/docs/authkit/sessions#signing-out)). A complete implementation therefore needs one of these designs, to be decided and prototyped:

- keep WorkOS access/refresh tokens in the app and add a narrow native implementation for refresh and the WorkOS logout URL; or
- move refresh-token custody to the Bun API and define an application session protocol for the iOS app.

Local logout is not enough: Food Guide must delete its stored session and also open the WorkOS logout endpoint using the `sid`, otherwise the Hosted UI browser session may immediately authenticate again. Conversely, remote revocation or an expired maximum session must eventually clear local credentials when refresh returns a terminal result ([WorkOS signing-out flow](https://workos.com/docs/authkit/sessions#signing-out)).

## Responsibility boundary

| WorkOS owns | Food Guide owns |
| --- | --- |
| User identity and identity-provider linkage | The local User-to-`workos_user_id` mapping |
| Hosted sign-in/signup/recovery/verification UI | Signed-out/loading/error/cancellation app states |
| Password policy, social-provider configuration, MFA if enabled | `ASWebAuthenticationSession`, state validation, and PKCE-verifier lifecycle |
| Invitation records and delivery for the dashboard-driven first version | The invitation-completion UX for a local native build |
| WorkOS session records; issuance, rotation, expiry, and revocation of tokens | Secure token custody, refresh orchestration, and logout orchestration until the lifecycle design is chosen |
| Signing keys and JWKS publication | JWT validation on every API request and failure behavior |
| Authentication: proving who the caller is | Authorization: deriving the caller from `sub`, assigning every Entry to that user, and filtering every read/write by that owner |

## Decisions surfaced for the implementation specification

1. **Session ownership:** direct native WorkOS token management versus a Bun-managed application session. The Swift SDK's missing public refresh/logout surface makes this a real design decision, not an implementation detail.
2. **Invitation strictness:** whether possession of an application-wide invite link is sufficient, given that WorkOS does not bind such an invite to the invited email without an Organization.
3. **Invitation completion UX:** browser completion followed by manually reopening the app, or a universal-link/associated-domain path back into Food Guide.
4. **Authentication methods:** which Hosted UI methods to enable initially (email/password, Magic Auth, Apple, or others). This is dashboard configuration, but it affects testing and account-recovery expectations.
