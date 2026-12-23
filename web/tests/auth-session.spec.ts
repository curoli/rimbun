import { expect, test, type Page } from "@playwright/test";
import type { DocumentRecord, SiteSettings, User } from "../src/api/types";

const editor: User = {
  id: "admin-1", username: "editor", display_name: "Editor", email: "editor@example.test",
  role: "admin", created_at: "2026-05-05T12:00:00Z",
};
const reader: User = {
  ...editor, id: "reader-1", username: "reader", display_name: "Reader",
  email: "reader@example.test", role: "normal",
};
const document: DocumentRecord = {
  id: "doc-1", slug: "city-notes", title: "City Notes", visibility: "authenticated",
  markdown_policy: {}, created_by: editor.id, created_at: editor.created_at,
};
const siteSettings: SiteSettings = {
  brand_name: "Rimbun", browser_title: "Rimbun", color_scheme: "default",
  default_language: "en", updated_at: editor.created_at,
};

function deferred() {
  let release!: () => void;
  const promise = new Promise<void>((resolve) => { release = resolve; });
  return { promise, release };
}

async function mockDelayedRestore(page: Page, user: User | null) {
  const restore = deferred();
  let meCalls = 0;
  let usersCalls = 0;
  let variantsCalls = 0;
  await page.route("**/*", async (route) => {
    const path = new URL(route.request().url()).pathname;
    if (!path.startsWith("/api/")) return route.continue();
    if (path === "/api/me") {
      meCalls += 1;
      await restore.promise;
      return user
        ? route.fulfill({ json: user })
        : route.fulfill({ status: 401, json: { error: "authentication required" } });
    }
    if (path === "/api/site-settings") return route.fulfill({ json: siteSettings });
    if (path === "/api/documents") return route.fulfill({ json: [document] });
    if (path === "/api/documents/city-notes" || path === "/api/documents/doc-1") {
      return route.fulfill({ json: { document, sections: [] } });
    }
    if (path === "/api/users") {
      usersCalls += 1;
      return route.fulfill({ json: [editor] });
    }
    if (path === "/api/admin/variant-collections") {
      variantsCalls += 1;
      return route.fulfill({ json: [] });
    }
    return route.abort();
  });
  return { restore, meCalls: () => meCalls, usersCalls: () => usersCalls, variantsCalls: () => variantsCalls };
}

const adminDeepLinks = [
  { path: "/documents/city-notes/outline", ready: "Create Child Section" },
  { path: "/documents/city-notes/settings", ready: "Document Settings" },
  { path: "/admin/users", ready: "Users" },
  { path: "/admin/variant-collections", ready: "Variant Collections" },
  { path: "/admin/site-settings", ready: "Site Settings" },
];

for (const { path, ready } of adminDeepLinks) {
  test(`authenticated admin can open ${path} while session restoration is pending`, async ({ page }) => {
    const mock = await mockDelayedRestore(page, editor);
    try {
      await page.goto(path);
      await expect.poll(mock.meCalls).toBe(1);
    } finally {
      mock.restore.release();
    }
    await expect(page.getByRole("button", { name: /Editor @editor/ })).toBeVisible();
    await expect(page).toHaveURL(path);
    await expect(page.getByRole("heading", { name: ready, exact: true })).toBeVisible();
    expect(mock.meCalls()).toBe(1);
    if (path === "/admin/users") await expect.poll(mock.usersCalls).toBe(1);
    if (path === "/admin/variant-collections") await expect.poll(mock.variantsCalls).toBe(1);
  });
}

test("the signed-in profile deep link waits for restoration too", async ({ page }) => {
  const mock = await mockDelayedRestore(page, reader);
  try {
    await page.goto("/profile");
    await expect.poll(mock.meCalls).toBe(1);
  } finally {
    mock.restore.release();
  }
  await expect(page.getByRole("button", { name: /Reader @reader/ })).toBeVisible();
  await expect(page).toHaveURL("/profile");
  await expect(page.getByRole("heading", { name: "Your account", exact: true })).toBeVisible();
  expect(mock.meCalls()).toBe(1);
});

for (const user of [null, reader]) {
  test(`${user ? "non-admin" : "signed-out user"} cannot open user administration`, async ({ page }) => {
    const mock = await mockDelayedRestore(page, user);
    try {
      await page.goto("/admin/users");
      await expect.poll(mock.meCalls).toBe(1);
    } finally {
      mock.restore.release();
    }
    await expect(page).toHaveURL("/");
    await expect(page.getByRole("heading", { name: /Documents/ })).toBeVisible();
    if (user) await expect(page.getByRole("button", { name: /Reader @reader/ })).toBeVisible();
    else await expect(page.getByRole("link", { name: "Login", exact: true })).toBeVisible();
    expect(mock.usersCalls()).toBe(0);
    expect(mock.meCalls()).toBe(1);
  });
}

async function rememberAccounts(page: Page, accounts: { user: User; sessionToken: string }[]) {
  await page.addInitScript((stored) => {
    localStorage.setItem("rimbun.available_accounts", JSON.stringify(stored));
    localStorage.setItem("rimbun.active_session_token", stored[0].sessionToken);
  }, accounts);
}

test("an expired cached admin session is checked before requesting admin data", async ({ page }) => {
  await rememberAccounts(page, [{ user: editor, sessionToken: "expired-admin-token" }]);
  const mock = await mockDelayedRestore(page, null);
  try {
    await page.goto("/admin/users");
    await expect.poll(mock.meCalls).toBe(1);
  } finally {
    mock.restore.release();
  }
  await expect(page).toHaveURL("/");
  await expect(page.getByRole("link", { name: "Login", exact: true })).toBeVisible();
  expect(mock.meCalls()).toBe(2); // expired header, then cookie-only fallback
  expect(mock.usersCalls()).toBe(0);
  expect(await page.evaluate(() => localStorage.getItem("rimbun.active_session_token"))).toBeNull();
});

for (const action of ["logout", "switch"] as const) {
  test(`${action} supersedes a stalled restoration without resurrecting the previous account`, async ({ page }) => {
    const accounts = [{ user: editor, sessionToken: "editor-token" }];
    if (action === "switch") accounts.push({ user: reader, sessionToken: "reader-token" });
    await rememberAccounts(page, accounts);
    const oldRestore = deferred();
    let restoreStarted = false;
    let restoreResponded = false;
    let logoutCalls = 0;
    let switchLookups = 0;
    await page.route("**/*", async (route) => {
      const path = new URL(route.request().url()).pathname;
      if (!path.startsWith("/api/")) return route.continue();
      if (path === "/api/me") {
        const token = route.request().headers()["x-rimbun-session"];
        if (token === "editor-token") {
          restoreStarted = true;
          await oldRestore.promise;
          try {
            await route.fulfill({ json: editor });
          } finally {
            restoreResponded = true;
          }
          return;
        }
        expect(token).toBe("reader-token");
        switchLookups += 1;
        return route.fulfill({ json: reader });
      }
      if (path === "/api/auth/logout") {
        expect(route.request().headers()["x-rimbun-session"]).toBe("editor-token");
        logoutCalls += 1;
        return route.fulfill({ json: { status: "ok" } });
      }
      if (path === "/api/site-settings") return route.fulfill({ json: siteSettings });
      if (path === "/api/documents") return route.fulfill({ json: [document] });
      return route.abort();
    });
    try {
      await page.goto("/");
      await expect.poll(() => restoreStarted).toBe(true);
      await page.getByRole("button", { name: /Editor @editor/ }).click();
      // The explicit action must complete while the obsolete GET remains stalled.
      if (action === "logout") {
        await page.getByRole("button", { name: /Logout current account/ }).click();
        await expect(page).toHaveURL("/login");
        expect(logoutCalls).toBe(1);
      } else {
        await page.getByRole("button", { name: /Reader @reader/ }).click();
        await expect(page.locator(".account-trigger")).toHaveText(/Reader @reader/);
        expect(switchLookups).toBe(1);
      }
      expect(restoreResponded).toBe(false);
    } finally {
      oldRestore.release();
    }
    await expect.poll(() => restoreResponded).toBe(true);
    await expect(page.getByRole("button", { name: /Editor @editor/ })).toHaveCount(0);
    expect(await page.evaluate(() => localStorage.getItem("rimbun.active_session_token")))
      .toBe(action === "switch" ? "reader-token" : null);
    if (action === "switch") {
      await expect(page.locator(".account-trigger")).toHaveText(/Reader @reader/);
    }
  });
}
