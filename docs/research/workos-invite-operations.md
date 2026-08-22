# WorkOS invite-only operations, security, and cost

Research date: 2026-08-22. This note assesses an invite-only Food Guide with personal WorkOS Users and no WorkOS Organizations. It uses only first-party WorkOS sources.

## Conclusion

AuthKit can provide a closed-registration, personal-account system without Organizations. Disable public signup per environment, create application-wide invitations from the WorkOS Dashboard, and let WorkOS host the signup/sign-in UI and send its transactional emails. That is the lowest-maintenance starting point.

Two important boundaries remain:

1. An application-wide invitation is not a strict email allowlist. WorkOS explicitly permits an invitation without an Organization to be accepted with a different email address. It therefore proves possession of the invitation link, not ownership of the address entered by the administrator. ([Invitations](https://workos.com/docs/authkit/invitations#email-address-used-to-accept-an-invite))
2. The documented standalone User lifecycle has permanent deletion but no reversible deactivate/reactivate operation. Organization membership deactivation exists, but only when Organizations are used. Food Guide must decide whether “remove access” means permanent deletion or an application-owned suspension policy. ([User API](https://workos.com/docs/reference/authkit/user#delete-a-user), [Users and Organizations](https://workos.com/docs/authkit/users-organizations#membership-management))

WorkOS removes password storage, hosted authentication UI, email verification, invitation delivery, session issuance, and identity-linking mechanics from Food Guide. It does not remove authorization, per-user data isolation, account/data deletion policy, secret management, operational monitoring, or user support from Food Guide.

## Invite-only enrollment

- In each environment, disable **Sign up** under the Dashboard’s Authentication settings. With signup disabled, AuthKit and the API reject registration unless the flow contains a valid invitation code. ([Invite-only signup](https://workos.com/docs/authkit/invite-only-signup#disabling-signup), [Invitations](https://workos.com/docs/authkit/invitations#application-wide-invitations))
- Create invitations without an `organization_id`; WorkOS calls these application-wide invitations. For the initial small user set, the Dashboard path is **Users → Invites**. The API remains available later if Food Guide needs automation. ([Invite-only signup](https://workos.com/docs/authkit/invite-only-signup#inviting-users), [Invitation API](https://workos.com/docs/reference/authkit/invitation#send-an-invitation))
- The invitation object records `pending`, `accepted`, or `revoked` state and an `expires_at` timestamp. The API accepts `expires_in_days`, can resend a pending invitation, and can revoke an invitation. The reviewed application-invitation documentation does not state the Dashboard’s default expiry duration, so it should be observed in staging before the implementation specification fixes support instructions around it. ([Invitation API](https://workos.com/docs/reference/authkit/invitation))
- AuthKit normally accepts the invitation as part of authentication and activates any membership when applicable. A custom acceptance flow must fetch the invitation and verify that it is intended for the signed-in User. ([Invitation API](https://workos.com/docs/reference/authkit/invitation#accept-an-invitation))
- Accepting an invitation shortly after delivery counts as email verification. However, for an application-wide invitation the accepted identity may use a different email from the invitation recipient. ([Invitations](https://workos.com/docs/authkit/invitations#email-verification), [Invitations](https://workos.com/docs/authkit/invitations#without-organization-membership))

### Recommended initial administration

Use the WorkOS Dashboard for invitations and do not build an invitation screen in Food Guide. Keep public signup disabled. This meets the low-volume, local-build phase with the least custom code.

Before implementation, choose one enrollment guarantee:

- **Link-possession invite-only:** accept WorkOS’s default application-wide invitation behavior. This is simplest and still prevents public signup, but forwarded links can create an account under another email.
- **Strict invited-email enrollment:** add application-owned validation, such as a custom invitation acceptance flow or registration Action, and test all enabled authentication methods. This adds a server endpoint and policy maintenance. WorkOS Actions can synchronously allow or deny registration, but Food Guide must host, sign, monitor, and choose fail-open/fail-closed behavior for that endpoint. ([Actions](https://workos.com/docs/authkit/actions))

Organizations should not be introduced solely to tighten invitation matching: they add membership and tenant semantics that conflict with the confirmed personal-account model, and even organization invitations can be accepted by another address on the same corporate domain. ([Invitations](https://workos.com/docs/authkit/invitations#with-organization-membership))

## User removal and account lifecycle

The documented standalone User API supports permanent, irreversible deletion. Session APIs support listing and revoking active sessions. The standalone User object/API does not expose an inactive status; WorkOS documents reversible deactivation on Organization memberships instead. ([User API](https://workos.com/docs/reference/authkit/user#delete-a-user), [Session API](https://workos.com/docs/reference/authkit/session), [Users and Organizations](https://workos.com/docs/authkit/users-organizations#when-to-use-deletion-vs-deactivation))

Consequences for Food Guide:

- **Permanent removal:** coordinate deletion of the WorkOS User with deletion of that User’s Food Guide data. A `user.deleted` event exists if automated reconciliation is later required. ([User events](https://workos.com/docs/events#user-events))
- **Temporary suspension:** Food Guide must own a local status/denylist and enforce it on every API request. Revoking current sessions is useful, but without a persistent authentication or authorization denial the User can authenticate again.
- **Immediate access removal:** JWT access tokens are independently verifiable until their configured expiry. Configure a short access-token duration and either check local User status per request or accept bounded revocation delay. WorkOS exposes session lifetime and access-token duration in the application’s Sessions settings. ([Sessions](https://workos.com/docs/authkit/sessions#configuring-sessions))

This lifecycle decision belongs in the implementation specification; WorkOS does not eliminate it.

## Email delivery

WorkOS sends AuthKit transactional emails by default, including invitations, password reset, and Magic Auth. Keeping that default means Food Guide does not need an email provider, templates, or invitation webhooks. ([Custom Emails](https://workos.com/docs/authkit/custom-emails))

- Staging sends from `workos.dev`; production uses `workos-mail.com` unless a custom domain or provider is configured. WorkOS describes delivery from the shared production domain as best-effort and recommends a custom domain or custom provider before production traffic. ([Email Domain](https://workos.com/docs/custom-domains/email))
- A WorkOS custom domain covering AuthKit, Admin Portal, and email sender is currently **$99/month**. A custom email provider instead brings that provider’s own account, domain, delivery, suppression, and cost operations. ([Pricing](https://workos.com/pricing), [Custom Email Providers](https://workos.com/docs/authkit/custom-email-providers))
- Default-provider mail is subject to adaptive deliverability limits in addition to API rate limits. For the intended small invite-only population, this is unlikely to drive architecture, but failed invitations remain a support concern. ([Rate limits](https://workos.com/docs/reference/rate-limits#email-deliverability))
- If Food Guide disables WorkOS email, Dashboard-created invitations require consuming `invitation.created` through the Events API or webhooks, fetching the sensitive invitation details, and sending the message itself. That materially increases maintenance and is not recommended initially. ([Custom Emails](https://workos.com/docs/authkit/custom-emails#invitations))

## Environments, applications, redirects, and domains

- A workspace includes fully isolated staging and production environments. Users, keys, webhook endpoints, branding, and other configuration do not carry over. Staging is for development and testing; WorkOS says real end users belong in production. ([Environments](https://workos.com/docs/authkit/environments))
- Food Guide should use staging for development with test identities, then reproduce configuration in production for invited real users—even while the iOS app itself is installed from local builds. Production requires a payment method even when AuthKit usage remains in the free tier. ([Environments](https://workos.com/docs/authkit/environments#when-to-use-production), [Billing](https://workos.com/docs/dashboard/billing))
- Create or use one WorkOS Application for the iOS client. Applications own client IDs, redirect URIs, session policy, and credentials. Dashboard-created invitations use the environment’s default Application, so that default must be the correctly configured iOS Application or invitations should be issued in explicit application context via API. ([Applications](https://workos.com/docs/authkit/applications))
- Authentication, password reset, and invitation links route according to the Application’s redirect configuration. The exact native callback/deep-link choice is an iOS integration decision, but the redirect must be registered in each WorkOS environment and exactly matched by the app flow. ([Applications](https://workos.com/docs/authkit/applications#getting-started))
- A custom AuthKit or email domain is optional. Hosted WorkOS domains are sufficient for the initial release; no Food Guide web login UI or custom authentication domain is required. Custom domains are production-only and currently cost $99/month. ([Environments](https://workos.com/docs/authkit/environments#key-differences), [Pricing](https://workos.com/pricing))

## Pricing and limits

As currently published:

- Staging is free. Production requires billing information. ([Environments](https://workos.com/docs/authkit/environments#when-to-use-staging), [Billing](https://workos.com/docs/dashboard/billing))
- AuthKit is free for up to **1 million monthly active users**; an active User performs a User action such as signup, sign-in, or profile update during the calendar month. Each additional million is listed at **$2,500/month**. ([Pricing](https://workos.com/pricing))
- Social authentication, email/password, Magic Auth, MFA, email verification, passkeys, and RBAC are listed as included AuthKit capabilities. Enterprise SSO and Directory Sync are separately priced connection products and are unnecessary for this personal-account scope. ([Pricing](https://workos.com/pricing))
- General authenticated requests are limited to 6,000 per 60 seconds per API key. AuthKit `/user_management/*` limits are 1,000 reads and 500 writes per 10 seconds per environment, with tighter per-identity authentication and email limits. ([Rate limits](https://workos.com/docs/reference/rate-limits))

Pricing is operationally volatile; verify it again before enabling production billing.

## Security and privacy responsibilities

WorkOS reports SOC 2 Type 2 certification, GDPR and CCPA compliance, annual third-party penetration tests, and external code audits. Its DPA describes logical tenant separation, access controls, incident response, backups, and encryption in transit and at rest where appropriate. The DPA also permits cross-border transfers, including to the United States, and relies on listed subprocessors. ([Security](https://workos.com/security), [Data Processing Addendum](https://workos.com/legal/data-processing-addendum), [Subprocessors](https://workos.com/legal/subprocessors))

These controls support vendor due diligence; they do not make Food Guide compliant by themselves. Food Guide still determines the lawful purpose and retention of meal data, publishes appropriate privacy information, handles user data requests, and coordinates deletion across its database and WorkOS.

Operational security requirements:

- Keep WorkOS secret keys exclusively on the server. WorkOS states that API keys can perform any API request and must not appear in client code or source control. Production keys are displayed only once. ([API authentication](https://workos.com/docs/reference/api-authentication))
- Store separate staging and production keys in managed secrets. Maintain an owner, inventory, incident-revocation procedure, and periodic rotation runbook. The official API-authentication page documents key creation/management and secrecy, but not an automatic rotation policy; rotation remains a Food Guide operation.
- Validate access-token signature, issuer, audience/application context, and expiration on every protected API request, then derive the Food Guide owner from the stable WorkOS `sub` User ID—not from an email supplied by the client. WorkOS documents JWT validation and the `sub`, `sid`, `iss`, and `exp` claims. ([Sessions](https://workos.com/docs/authkit/sessions#access-token))
- Configure short access-token duration, bounded session lifetime, and an inactivity policy in the Dashboard. Decide whether MFA is required; hosted AuthKit can enforce TOTP MFA per environment without Food Guide implementing factor enrollment UI. ([Sessions](https://workos.com/docs/authkit/sessions#configuring-sessions), [MFA](https://workos.com/docs/authkit/mfa))
- Monitor WorkOS status and authentication failures, update SDKs, and test the full flow after redirect, email, provider, or session-policy changes.

## Events and webhooks

No event consumer is required for the minimal design if Food Guide creates its local User record on first successful authenticated request, keeps WorkOS email enabled, and treats account deletion as a coordinated administrative operation.

Add event synchronization only when a concrete requirement needs it:

- `user.deleted` (and possibly `user.updated`) if Dashboard changes must promptly update local lifecycle state;
- `invitation.created` if WorkOS email is disabled while invitations remain Dashboard-administered.

WorkOS recommends the pull-based Events API over webhooks for user data synchronization because it is ordered and replayable. Webhooks require a public HTTPS endpoint, signature verification, idempotency/order handling, retries, and another signing secret. ([Data syncing](https://workos.com/docs/events/data-syncing), [Webhooks](https://workos.com/docs/events/data-syncing/webhooks))

## Maintenance Food Guide retains

1. Configure and reproduce authentication methods, public-signup state, redirects, sessions, branding, and email settings in staging and production.
2. Invite, resend, revoke, and support Users; decide strict-email versus link-possession enrollment.
3. Secure and rotate WorkOS server keys and any event/action secrets.
4. Validate tokens and enforce every Entry query and mutation against the authenticated WorkOS User ID.
5. Own local User status, account/data deletion, retention, privacy requests, and any synchronization with WorkOS.
6. Handle provider outages and email delivery failures, monitor billing/usage, and update dependencies.
7. Re-test authentication, invitation, refresh, logout, removal, and cross-user isolation after configuration or SDK changes.

## Decisions surfaced for the specification

1. Is possession of an application-wide invitation link sufficient, or must the accepted WorkOS User email exactly match the administrator-entered address?
2. Is access removal always permanent deletion, or does Food Guide need reversible suspension while retaining Entries?
3. What happens to a User’s Entries when the WorkOS User is deleted: immediate cascade deletion, a retention window, or anonymization?
4. Which authentication methods are enabled initially: email/password, Magic Auth, passkeys, social providers, and/or mandatory MFA?
5. What access-token duration, maximum session lifetime, inactivity timeout, and acceptable disable-to-enforcement delay should apply to local-build iOS clients?
6. Is the shared WorkOS email domain acceptable for the initial real-user phase, with a custom domain/provider deferred until delivery or branding warrants its cost?
7. Should production account changes remain coordinated manual operations, or must Food Guide consume User events from day one?
