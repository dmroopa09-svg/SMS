import { API_BASE_URL, API_TIMEOUT, API_ENDPOINTS } from '../config/api';

export { API_ENDPOINTS };

const REFRESH_ENDPOINT = API_ENDPOINTS.auth.refresh;

/**
 * Silent Windows re-login used when the JWT can no longer be refreshed
 * (laptop asleep, long break, tab in the background). Same endpoint the app
 * uses at start-up; the browser sends the Windows credentials, no prompt.
 */
const SILENT_LOGIN_ENDPOINT =
  (API_ENDPOINTS.auth as Record<string, string>).loginAgent ?? '/api/auth/login-agent';

/**
 * THE ONE PLACE that converts the API's `expiresIn` into milliseconds.
 * AuthController returns `expiresIn = _expirationMinutes` (JwtSettings:ExpirationMinutes), i.e. MINUTES,
 * for login, login-agent and refresh.
 */
export function expiresInToMs(expiresIn: number): number {
  if (!expiresIn || expiresIn <= 0) return 0;
  return expiresIn * 60_000;
}

/** Written by every path that obtains a token, so they cannot disagree again. */
export function storeTokenExpiry(expiresIn: number): void {
  localStorage.setItem('auth_expires_at', String(Date.now() + expiresInToMs(expiresIn)));
}

class ApiError extends Error {
  constructor(
    public code: string,
    message: string,
    public status?: number
  ) {
    super(message);
    this.name = 'ApiError';
  }
}

/** Refresh this long before expiry. */
const REFRESH_MARGIN_MS = 120_000;

const tokenExpiresAt = (): number | null => {
  const v = localStorage.getItem('auth_expires_at');
  const n = v ? parseInt(v, 10) : NaN;
  return Number.isFinite(n) ? n : null;
};

export class ApiClient {
  private baseUrl: string;
  private timeout: number;
  /** One renewal at a time: every request that needs a new token waits on the same promise. */
  private renewPromise: Promise<boolean> | null = null;

  constructor(baseUrl: string = API_BASE_URL, timeout: number = API_TIMEOUT) {
    this.baseUrl = baseUrl;
    this.timeout = timeout;

    // Coming back to the tab / network after a break or sleep: renew BEFORE the
    // first click, so "End break", saves and loads never hit an expired token.
    if (typeof window !== 'undefined') {
      const wake = () => {
        if (document.visibilityState === 'visible') void this.ensureFreshToken();
      };
      document.addEventListener('visibilitychange', wake);
      window.addEventListener('focus', wake);
      window.addEventListener('online', wake);
    }
  }

  // ==============================
  // TOKEN RENEWAL
  // ==============================

  /** JWT refresh. Raw fetch on purpose (must not re-enter request()). */
  private async tryRefresh(): Promise<boolean> {
    const token = localStorage.getItem('auth_token');
    if (!token) return false;

    const response = await this.fetchWithTimeout(`${this.baseUrl}${REFRESH_ENDPOINT}`, {
      method: 'POST',
      headers: { Authorization: `Bearer ${token}`, 'Content-Type': 'application/json' },
      credentials: 'omit', // never send Windows credentials to a JWT endpoint
    });
    if (!response.ok) return false;

    const data = await response.json().catch(() => ({}));
    return this.acceptToken(data);
  }

  /** Windows (Negotiate) login, silently - works even when the old JWT is long expired. */
  private async trySilentLogin(): Promise<boolean> {
    // [HttpGet("login-agent")] with Negotiate - the browser answers the Windows challenge itself.
    const response = await this.fetchWithTimeout(`${this.baseUrl}${SILENT_LOGIN_ENDPOINT}`, {
      method: 'GET',
      credentials: 'include',
    });
    if (!response.ok) return false;

    const data = await response.json().catch(() => ({}));
    return this.acceptToken(data);
  }

  private acceptToken(data: any): boolean {
    const token = data?.token ?? data?.accessToken;
    if (!token) return false;

    localStorage.setItem('auth_token', token);
    storeTokenExpiry(data.expiresIn);
    if (data.user) localStorage.setItem('auth_user', JSON.stringify(data.user));

    // Let authService re-arm its timer off the new lifetime.
    window.dispatchEvent(new CustomEvent('auth:refreshed', { detail: { expiresIn: data.expiresIn } }));
    return true;
  }

  /**
   * Get a working token: JWT refresh first, Windows re-login if that fails.
   * Network errors are NOT a logout - they return false and the caller just fails this request.
   */
  private async renewSession(): Promise<boolean> {
    if (this.renewPromise) return this.renewPromise;

    this.renewPromise = (async () => {
      try {
        if (await this.tryRefresh()) return true;
      } catch (err) {
        console.warn('Token refresh failed, trying Windows sign-in:', err);
      }
      try {
        if (await this.trySilentLogin()) return true;
      } catch (err) {
        console.warn('Silent sign-in failed:', err);
      }
      return false;
    })().finally(() => {
      this.renewPromise = null;
    });

    return this.renewPromise;
  }

  /** Public so authService can delegate rather than keep a second implementation. */
  async refreshToken(): Promise<boolean> {
    return this.renewSession();
  }

  /** Renew if the token is expired or about to expire. Safe to call any time. */
  async ensureFreshToken(): Promise<void> {
    const token = localStorage.getItem('auth_token');
    const expiresAt = tokenExpiresAt();
    if (!token || expiresAt === null) return;
    if (Date.now() >= expiresAt - REFRESH_MARGIN_MS) {
      await this.renewSession().catch(() => false);
    }
  }

  private signOutLocally(): void {
    localStorage.removeItem('auth_token');
    localStorage.removeItem('auth_user');
    localStorage.removeItem('auth_expires_at');
    window.dispatchEvent(new CustomEvent('auth:unauthorized'));
  }

  // ==============================
  // REQUESTS
  // ==============================

  private async fetchWithTimeout(url: string, init: RequestInit): Promise<Response> {
    const controller = new AbortController();
    const timeoutId = setTimeout(() => controller.abort(), this.timeout);
    try {
      return await fetch(url, { ...init, signal: controller.signal });
    } finally {
      clearTimeout(timeoutId);
    }
  }

  private buildHeaders(options: RequestInit, withAuth: boolean): Record<string, string> {
    const headers: Record<string, string> = {
      'Content-Type': 'application/json',
      ...((options.headers as Record<string, string>) || {}),
    };
    const token = localStorage.getItem('auth_token');
    if (withAuth && token) headers['Authorization'] = `Bearer ${token}`;
    return headers;
  }

  private async toApiError(response: Response): Promise<ApiError> {
    const errorData = await response.json().catch(() => ({
      error: { code: 'UNKNOWN_ERROR', message: `HTTP ${response.status}` },
    }));
    return new ApiError(
      errorData?.error?.code ?? 'UNKNOWN_ERROR',
      errorData?.error?.message ?? `HTTP ${response.status}`,
      response.status
    );
  }

  private async readBody<T>(response: Response): Promise<T> {
    const contentType = response.headers.get('content-type');
    if (!contentType?.includes('application/json')) return {} as T;
    return (await response.json()) as T;
  }

  private async request<T>(endpoint: string, options: RequestInit = {}): Promise<T> {
    const isWindowsAuthEndpoint =
      endpoint.includes('/auth/login') || endpoint.includes('/auth/login-agent');
    const isRefreshEndpoint = endpoint.includes(REFRESH_ENDPOINT);
    const usesJwt = !isWindowsAuthEndpoint && !isRefreshEndpoint;

    // 1. Expired or about to expire -> renew first (waits if a renewal is already running).
    if (usesJwt) await this.ensureFreshToken();

    try {
      const send = () =>
        this.fetchWithTimeout(`${this.baseUrl}${endpoint}`, {
          ...options,
          headers: this.buildHeaders(options, usesJwt),
          credentials: isWindowsAuthEndpoint ? 'include' : 'omit',
        });

      let response = await send();

      // 2. Still 401 (token revoked / clock skew) -> renew once and resend the SAME request.
      //    A 401 means the server did not run it, so resending a POST (e.g. End break) is safe.
      if (response.status === 401 && usesJwt) {
        const renewed = await this.renewSession();
        if (!renewed) {
          this.signOutLocally();
          throw new ApiError('SESSION_EXPIRED', 'Your session has expired. Please sign in again.', 401);
        }
        response = await send();
        if (response.status === 401) {
          this.signOutLocally();
          throw new ApiError('SESSION_EXPIRED', 'Your session has expired. Please sign in again.', 401);
        }
      }

      // 3. Any other error is the request's own error - never a logout.
      if (!response.ok) throw await this.toApiError(response);

      return await this.readBody<T>(response);
    } catch (error) {
      if (error instanceof ApiError) throw error;
      if (error instanceof Error && error.name === 'AbortError') {
        throw new ApiError('TIMEOUT', 'Request timeout');
      }
      throw new ApiError('NETWORK_ERROR', error instanceof Error ? error.message : 'Network error');
    }
  }

  // ==============================
  // PUBLIC METHODS
  // ==============================

  async get<T>(endpoint: string): Promise<T> {
    return this.request<T>(endpoint, { method: 'GET' });
  }

  async post<T>(endpoint: string, data?: unknown): Promise<T> {
    return this.request<T>(endpoint, {
      method: 'POST',
      body: data ? JSON.stringify(data) : undefined,
    });
  }

  async put<T>(endpoint: string, data?: unknown): Promise<T> {
    return this.request<T>(endpoint, {
      method: 'PUT',
      body: data ? JSON.stringify(data) : undefined,
    });
  }

  async delete<T>(endpoint: string): Promise<T> {
    return this.request<T>(endpoint, { method: 'DELETE' });
  }
}

export const apiClient = new ApiClient();
