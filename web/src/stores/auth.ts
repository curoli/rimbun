import { defineStore } from "pinia";
import { toRaw } from "vue";

import * as authApi from "../api/auth";
import { ApiError, setActiveSessionToken } from "../api/client";
import type { LoginPayload, RegisterPayload } from "../api/auth";
import type { AuthSession, User } from "../api/types";

const STORAGE_KEY = "rimbun.available_accounts";
const ACTIVE_STORAGE_KEY = "rimbun.active_session_token";

export type AvailableAccount = {
  user: User;
  sessionToken: string;
};

type AuthState = {
  user: User | null;
  availableAccounts: AvailableAccount[];
  activeSessionToken: string | null;
  isLoading: boolean;
  error: string | null;
  hydrated: boolean;
  sessionChecked: boolean;
};

// Auth requests share one active session header. Keep pending work per store,
// outside reactive/persisted state, and serialize changes to that header.
// The raw Pinia $state is stable across component/action proxies.
type AuthOperation = {
  promise: Promise<void>;
  restoreController?: AbortController;
};
const authOperations = new WeakMap<object, AuthOperation>();

function queueAuthOperation(
  store: object,
  operation: () => Promise<void>,
  restoreController?: AbortController,
): Promise<void> {
  const previous = authOperations.get(store);
  // An explicit session change must not wait on a stalled, obsolete /me.
  if (!restoreController) previous?.restoreController?.abort();
  const promise = (previous?.promise.catch(() => undefined) ?? Promise.resolve()).then(operation);
  authOperations.set(store, { promise, restoreController });
  const cleanup = () => {
    if (authOperations.get(store)?.promise === promise) authOperations.delete(store);
  };
  void promise.then(cleanup, cleanup);
  return promise;
}

function isUser(value: unknown): value is User {
  if (!value || typeof value !== "object") {
    return false;
  }

  const candidate = value as Partial<User>;
  return (
    typeof candidate.id === "string" &&
    typeof candidate.username === "string" &&
    typeof candidate.display_name === "string" &&
    typeof candidate.email === "string" &&
    typeof candidate.role === "string" &&
    typeof candidate.created_at === "string"
  );
}

function normalizeStoredAccount(value: unknown): AvailableAccount | null {
  if (!value || typeof value !== "object") {
    return null;
  }

  const candidate = value as {
    user?: unknown;
    sessionToken?: unknown;
    session_token?: unknown;
  };

  const sessionToken =
    typeof candidate.sessionToken === "string"
      ? candidate.sessionToken
      : typeof candidate.session_token === "string"
        ? candidate.session_token
        : null;

  if (!sessionToken || !isUser(candidate.user)) {
    return null;
  }

  return {
    user: candidate.user,
    sessionToken,
  };
}

function loadStoredAccounts(): AvailableAccount[] {
  if (typeof window === "undefined") {
    return [];
  }

  const raw = window.localStorage.getItem(STORAGE_KEY);
  if (!raw) {
    return [];
  }

  try {
    const parsed = JSON.parse(raw) as unknown;
    if (!Array.isArray(parsed)) {
      return [];
    }

    return parsed
      .map(normalizeStoredAccount)
      .filter((account): account is AvailableAccount => account !== null);
  } catch {
    return [];
  }
}

function loadActiveSessionToken(): string | null {
  if (typeof window === "undefined") {
    return null;
  }
  return window.localStorage.getItem(ACTIVE_STORAGE_KEY);
}

function persistAccounts(accounts: AvailableAccount[], activeSessionToken: string | null) {
  if (typeof window === "undefined") {
    return;
  }

  window.localStorage.setItem(STORAGE_KEY, JSON.stringify(accounts));
  if (activeSessionToken) {
    window.localStorage.setItem(ACTIVE_STORAGE_KEY, activeSessionToken);
  } else {
    window.localStorage.removeItem(ACTIVE_STORAGE_KEY);
  }
}

export const useAuthStore = defineStore("auth", {
  state: (): AuthState => ({
    user: null,
    availableAccounts: [],
    activeSessionToken: null,
    isLoading: false,
    error: null,
    hydrated: false,
    sessionChecked: false,
  }),
  actions: {
    hydrateFromStorage() {
      if (this.hydrated) {
        return;
      }

      this.availableAccounts = loadStoredAccounts();
      this.activeSessionToken = loadActiveSessionToken();
      setActiveSessionToken(this.activeSessionToken);

      const activeAccount = this.availableAccounts.find(
        (account) => account.sessionToken === this.activeSessionToken,
      );
      this.user = activeAccount?.user ?? null;
      this.hydrated = true;
    },
    storeAccount(authSession: AuthSession) {
      const filtered = this.availableAccounts.filter(
        (account) => account.user.id !== authSession.user.id && account.sessionToken !== authSession.session_token,
      );
      this.availableAccounts = [
        ...filtered,
        {
          user: authSession.user,
          sessionToken: authSession.session_token,
        },
      ];
      this.activeSessionToken = authSession.session_token;
      this.user = authSession.user;
      setActiveSessionToken(authSession.session_token);
      persistAccounts(this.availableAccounts, this.activeSessionToken);
    },
    updateCurrentUser(user: User) {
      this.user = user;
      if (this.activeSessionToken) {
        this.availableAccounts = this.availableAccounts.map((account) =>
          account.sessionToken === this.activeSessionToken ? { ...account, user } : account,
        );
        persistAccounts(this.availableAccounts, this.activeSessionToken);
      }
    },
    removeAccount(sessionToken: string) {
      this.availableAccounts = this.availableAccounts.filter((account) => account.sessionToken !== sessionToken);
      if (this.activeSessionToken === sessionToken) {
        this.activeSessionToken = null;
      }
      persistAccounts(this.availableAccounts, this.activeSessionToken);
    },
    async restoreSession() {
      this.hydrateFromStorage();
      // App and page guards may call restoreSession together. Await the shared
      // operation (including a newer explicit change, if one was queued).
      for (;;) {
        const pending = authOperations.get(toRaw(this.$state));
        if (pending) {
          try {
            await pending.promise;
          } catch {
            // Explicit auth actions report their own errors. A guard still
            // needs to check the resulting session, or restore it if unchecked.
          }
          continue;
        }
        if (this.sessionChecked) return;

        const controller = new AbortController();
        const { signal } = controller;
        await queueAuthOperation(toRaw(this.$state), async () => {
          if (signal.aborted) return;
          this.isLoading = true;
          this.error = null;
          try {
            setActiveSessionToken(this.activeSessionToken);
            let user: User;
            try {
              user = await authApi.me(signal);
            } catch (error) {
              if (signal.aborted) return;
              if (error instanceof ApiError && error.status === 401 && this.activeSessionToken) {
                this.removeAccount(this.activeSessionToken);
                setActiveSessionToken(null);
                user = await authApi.me(signal);
              } else {
                throw error;
              }
            }
            if (signal.aborted) return;
            this.updateCurrentUser(user);
          } catch (error) {
            if (signal.aborted) return;
            if (!(error instanceof ApiError) || error.status !== 401) {
              this.error = error instanceof Error ? error.message : "Session restore failed";
            }
            if (this.activeSessionToken) this.removeAccount(this.activeSessionToken);
            setActiveSessionToken(null);
            this.user = null;
          } finally {
            if (!signal.aborted) this.sessionChecked = true;
            this.isLoading = false;
          }
        }, controller);
      }
    },
    async login(payload: LoginPayload) {
      return queueAuthOperation(toRaw(this.$state), async () => {
        this.hydrateFromStorage();
        this.isLoading = true;
        this.error = null;
        try {
          const authSession = await authApi.login(payload);
          this.storeAccount(authSession);
          this.sessionChecked = true;
        } catch (error) {
          this.error = error instanceof Error ? error.message : "Login failed";
          throw error;
        } finally {
          this.isLoading = false;
        }
      });
    },
    async register(payload: RegisterPayload) {
      return queueAuthOperation(toRaw(this.$state), async () => {
        this.hydrateFromStorage();
        this.isLoading = true;
        this.error = null;
        try {
          const authSession = await authApi.register(payload);
          this.storeAccount(authSession);
          this.sessionChecked = true;
        } catch (error) {
          this.error = error instanceof Error ? error.message : "Registration failed";
          throw error;
        } finally {
          this.isLoading = false;
        }
      });
    },
    async switchAccount(sessionToken: string) {
      return queueAuthOperation(toRaw(this.$state), async () => {
        this.hydrateFromStorage();
        this.isLoading = true;
        this.error = null;
        try {
          this.sessionChecked = false;
          this.user = null;
          this.activeSessionToken = sessionToken;
          setActiveSessionToken(sessionToken);
          const user = await authApi.me();
          this.updateCurrentUser(user);
          this.sessionChecked = true;
        } catch (error) {
          this.removeAccount(sessionToken);
          setActiveSessionToken(this.activeSessionToken);
          this.error = error instanceof Error ? error.message : "Account switch failed";
          throw error;
        } finally {
          this.isLoading = false;
        }
      });
    },
    async logout() {
      return queueAuthOperation(toRaw(this.$state), async () => {
        this.hydrateFromStorage();
        this.isLoading = true;
        this.error = null;
        const currentSessionToken = this.activeSessionToken;
        try {
          await authApi.logout();
          this.sessionChecked = false;
          this.user = null;
          if (currentSessionToken) {
            this.removeAccount(currentSessionToken);
          }
          const nextAccount = this.availableAccounts[this.availableAccounts.length - 1] ?? null;
          if (nextAccount) {
            this.activeSessionToken = nextAccount.sessionToken;
            setActiveSessionToken(nextAccount.sessionToken);
            const user = await authApi.me();
            this.updateCurrentUser(user);
          } else {
            this.activeSessionToken = null;
            setActiveSessionToken(null);
            persistAccounts(this.availableAccounts, this.activeSessionToken);
          }
          this.sessionChecked = true;
        } catch (error) {
          this.error = error instanceof Error ? error.message : "Logout failed";
          throw error;
        } finally {
          this.isLoading = false;
        }
      });
    },
  },
});
