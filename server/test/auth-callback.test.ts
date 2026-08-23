import { afterAll, beforeAll, expect, test } from "bun:test";
import { startTestServer, type TestServer } from "./harness.ts";

let server: TestServer;

beforeAll(async () => {
  server = await startTestServer();
});

afterAll(async () => {
  await server.close();
});

test("the callback host publishes the signed app association", async () => {
  const response = await server.fetch(
    new Request("http://server/.well-known/apple-app-site-association"),
  );

  expect(response.status).toBe(200);
  expect(response.headers.get("content-type")).toStartWith("application/json");
  expect(await response.json()).toEqual({
    webcredentials: {
      apps: ["UM3QPHF8E3.com.opentile.FoodGuide"],
    },
  });
});

test("a browser callback reveals no authorization details and is not stored", async () => {
  const response = await server.fetch(
    new Request(
      "http://server/auth/callback?code=sensitive-code-value&state=sensitive-state-value",
    ),
  );
  const body = await response.text();

  expect(response.status).toBe(200);
  expect(response.headers.get("cache-control")).toBe("no-store");
  expect(response.headers.get("referrer-policy")).toBe("no-referrer");
  expect(response.headers.get("content-type")).toStartWith("text/html");
  expect(body).toContain("Return to Food Guide");
  expect(body).not.toContain("sensitive-code-value");
  expect(body).not.toContain("sensitive-state-value");
});
