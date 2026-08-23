import { Hono } from "hono";
import { bearerAuthentication } from "./auth/bearer-authentication.ts";
import { createEntryRouter } from "./entries/entry-router.ts";
import type { EntryStore } from "./entries/entry-store.ts";

export type AppDependencies = {
  bearerToken: string;
  entryStore: EntryStore;
};

/**
 * Builds the application's request handler from its deployment token and Entry storage.
 *
 * Binds no socket, so a caller — the runtime in `index.ts`, or a test at Seam A — invokes it as
 * `app.fetch(request)` with a `Request` it constructed.
 */
export function createApp({ bearerToken, entryStore }: AppDependencies) {
  const app = new Hono();

  // Unauthenticated: the hosting platform probes this to decide whether the service is up.
  app.get("/health", (c) => c.json({ status: "ok" }));
  app.get("/.well-known/apple-app-site-association", (c) =>
    c.json({
      webcredentials: {
        apps: ["UM3QPHF8E3.com.opentile.FoodGuide"],
      },
    }),
  );
  app.get("/auth/callback", (c) => {
    c.header("Cache-Control", "no-store");
    c.header("Content-Security-Policy", "default-src 'none'; frame-ancestors 'none'");
    c.header("Referrer-Policy", "no-referrer");
    c.header("X-Content-Type-Options", "nosniff");
    return c.html(`<!doctype html>
<html lang="en">
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Return to Food Guide</title>
<main>
  <h1>Return to Food Guide</h1>
  <p>Close this page and reopen Food Guide.</p>
</main>
</html>`);
  });
  app.use("*", bearerAuthentication(bearerToken));
  app.route("/entries", createEntryRouter(entryStore));

  return app;
}
