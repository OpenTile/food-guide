import { createWorkOS } from "@workos-inc/node";
import { Hono, type Context } from "hono";
import { deleteCookie, getCookie, setCookie } from "hono/cookie";

const clientId = "client_01M0NNSG9GZFVT4GVPR03GS6BS";
const callbackUrl = "https://food-guide-staging.up.railway.app/auth/callback";
const applicationId = "UM3QPHF8E3.com.opentile.FoodGuide";
const sessionCookie = "food-guide-auth-boundary-prototype";
const attemptLifetimeMilliseconds = 10 * 60 * 1_000;

type Attempt = {
  codeVerifier: string;
  createdAt: number;
  state: string;
};

type PrototypeSession = {
  accessToken: string;
  refreshToken: string;
};

type JwtEvidence = {
  alg: string | null;
  aud: string[];
  clientId: string | null;
};

/**
 * Creates the throwaway AuthKit boundary companion used only by issue 29's prototype branch.
 *
 * Sessions and pending PKCE attempts live in memory and disappear whenever the process restarts.
 */
export function createPrototypeAuthKitRouter() {
  const app = new Hono();
  const workos = createWorkOS({ clientId });
  const attempts = new Map<string, Attempt>();
  const sessions = new Map<string, PrototypeSession>();

  app.get("/.well-known/apple-app-site-association", (c) =>
    c.json(associatedDomainsDocument()),
  );
  app.get("/apple-app-site-association", (c) =>
    c.json(associatedDomainsDocument()),
  );

  app.get("/auth/callback", (c) =>
    c.html(
      "<h1>Food Guide authentication prototype</h1><p>The callback reached the server instead of the native authentication session.</p>",
    ),
  );

  app.post("/prototype/auth/bun/start", async (c) => {
    discardExpiredAttempts(attempts);
    const authorization = await workos.userManagement.getAuthorizationUrlWithPKCE({
      provider: "authkit",
      redirectUri: callbackUrl,
    });
    const attemptId = crypto.randomUUID();
    attempts.set(attemptId, {
      codeVerifier: authorization.codeVerifier,
      createdAt: Date.now(),
      state: authorization.state,
    });

    return c.json({ authorizationUrl: authorization.url, attemptId });
  });

  app.post("/prototype/auth/bun/exchange", async (c) => {
    const input = await c.req.json<{
      attemptId?: string;
      code?: string;
      state?: string;
    }>();
    const attempt = input.attemptId ? attempts.get(input.attemptId) : undefined;
    if (input.attemptId) attempts.delete(input.attemptId);
    if (
      !attempt ||
      !input.code ||
      !input.state ||
      attempt.state !== input.state ||
      Date.now() - attempt.createdAt > attemptLifetimeMilliseconds
    ) {
      return c.json({ error: "The authentication attempt is missing or expired." }, 400);
    }

    const authentication = await workos.userManagement.authenticateWithCode({
      code: input.code,
      codeVerifier: attempt.codeVerifier,
    });
    const prototypeSessionId = crypto.randomUUID();
    sessions.set(prototypeSessionId, {
      accessToken: authentication.accessToken,
      refreshToken: authentication.refreshToken,
    });
    setCookie(c, sessionCookie, prototypeSessionId, cookieOptions);

    return c.json({
      ...jwtEvidence(authentication.accessToken),
      accessTokenChanged: false,
      refreshTokenRotated: false,
      sessionLocation: "Bun memory; iOS receives only an HTTP-only session cookie",
    });
  });

  app.post("/prototype/auth/bun/refresh", async (c) => {
    const session = prototypeSession(c, sessions);
    if (!session) return c.json({ error: "No Bun-managed prototype session." }, 401);

    const authentication = await workos.userManagement.authenticateWithRefreshToken({
      refreshToken: session.value.refreshToken,
    });
    const accessTokenChanged = authentication.accessToken !== session.value.accessToken;
    const refreshTokenRotated = authentication.refreshToken !== session.value.refreshToken;
    sessions.set(session.id, {
      accessToken: authentication.accessToken,
      refreshToken: authentication.refreshToken,
    });

    return c.json({
      ...jwtEvidence(authentication.accessToken),
      accessTokenChanged,
      refreshTokenRotated,
      sessionLocation: "Bun memory; iOS receives only an HTTP-only session cookie",
    });
  });

  app.post("/prototype/auth/bun/logout", (c) => {
    const session = prototypeSession(c, sessions);
    if (!session) return c.json({ error: "No Bun-managed prototype session." }, 401);

    const sessionId = jwtPayload(session.value.accessToken).sid;
    if (typeof sessionId !== "string") {
      return c.json({ error: "The access token has no session identifier." }, 400);
    }

    sessions.delete(session.id);
    deleteCookie(c, sessionCookie, { path: "/prototype/auth", secure: true });
    return c.json({
      logoutUrl: workos.userManagement.getLogoutUrl({
        sessionId,
        returnTo: callbackUrl,
      }),
      localSessionCleared: true,
    });
  });

  app.post("/prototype/auth/native/evidence", (c) => {
    const authorization = c.req.header("Authorization");
    if (!authorization?.startsWith("Bearer ")) {
      return c.json({ error: "No bearer access token was received." }, 401);
    }

    return c.json({
      ...jwtEvidence(authorization.slice("Bearer ".length)),
      authorizationHeaderReceived: true,
    });
  });

  return app;
}

const cookieOptions = {
  httpOnly: true,
  maxAge: 2 * 24 * 60 * 60,
  path: "/prototype/auth",
  sameSite: "Strict" as const,
  secure: true,
};

function associatedDomainsDocument() {
  return {
    applinks: {
      details: [
        {
          appIDs: [applicationId],
          components: [{ "/": "/auth/callback", comment: "AuthKit prototype callback" }],
        },
      ],
    },
    webcredentials: {
      apps: [applicationId],
    },
  };
}

function discardExpiredAttempts(attempts: Map<string, Attempt>) {
  const now = Date.now();
  for (const [id, attempt] of attempts) {
    if (now - attempt.createdAt > attemptLifetimeMilliseconds) attempts.delete(id);
  }
}

function prototypeSession(
  c: Context,
  sessions: Map<string, PrototypeSession>,
) {
  const id = getCookie(c, sessionCookie);
  const value = id ? sessions.get(id) : undefined;
  return id && value ? { id, value } : undefined;
}

function jwtEvidence(token: string): JwtEvidence {
  const header = jwtPart(token, 0);
  const payload = jwtPayload(token);
  const audience = payload.aud;
  return {
    alg: typeof header.alg === "string" ? header.alg : null,
    aud:
      typeof audience === "string"
        ? [audience]
        : Array.isArray(audience)
          ? audience.filter((value): value is string => typeof value === "string")
          : [],
    clientId: typeof payload.client_id === "string" ? payload.client_id : null,
  };
}

function jwtPayload(token: string): Record<string, unknown> {
  return jwtPart(token, 1);
}

function jwtPart(token: string, index: number): Record<string, unknown> {
  const encoded = token.split(".")[index];
  if (!encoded) throw new Error("The access token is not a JWT.");
  return JSON.parse(Buffer.from(encoded, "base64url").toString("utf8"));
}
