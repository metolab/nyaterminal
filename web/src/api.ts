export interface AdminState {
  initialized: boolean;
  authenticated: boolean;
  allow_uv_preferred: boolean;
  rp_id?: string;
  public_url?: string;
  relay_port?: number;
  self_signed_tls?: boolean;
  relay_version?: string;
  protocol_version?: number;
  min_protocol_version?: number;
  default_update_source?: string;
  upgrade_command?: string;
  online_nodes?: number;
  total_nodes?: number;
}

export interface NodeRecord {
  node_id: string;
  display_name: string;
  fingerprint: string;
  dual_fingerprint?: string;
  platform: string;
  capabilities: { host: boolean; client: boolean };
  online: boolean;
  last_seen_unix: number;
  lan_endpoints: string[];
  public_endpoints: string[];
  labels: Record<string, string>;
  relay_carrier: string | null;
  version: string | null;
}

export interface JoinTokenRecord {
  token_id: string;
  label: string;
  display_name: string | null;
  labels: Record<string, string>;
  public_endpoints: string[];
  max_uses: number;
  used_count: number;
  expires_at: number;
  created_at: number;
  revoked: boolean;
}

export interface CreateJoinTokenResponse {
  token: string;
  record: JoinTokenRecord;
  install_command: string;
  upgrade_command: string;
}

export interface PendingEnrollment {
  enrollment_id: string;
  node_id: string;
  display_name: string;
  fingerprint: string;
  dual_fingerprint?: string;
  verification_code: string;
  platform: string;
  capabilities: { host: boolean; client: boolean };
  status: 'pending' | 'approved' | 'rejected' | 'expired';
  expires_at: number;
}

export interface PasskeyRecord {
  credential_id: string;
  label: string;
  created_at: number;
  last_used_at: number;
}

export class ApiError extends Error {
  readonly status: number;

  constructor(status: number, message: string) {
    super(message);
    this.name = 'ApiError';
    this.status = status;
  }
}

export function isUnauthorizedError(err: unknown): boolean {
  return err instanceof ApiError && err.status === 401;
}

export function isAbortError(err: unknown): boolean {
  return err instanceof DOMException && err.name === 'AbortError';
}

export function b64urlToBytes(b64url: string): Uint8Array {
  const pad = '='.repeat((4 - (b64url.length % 4)) % 4);
  const b64 = (b64url + pad).replace(/-/g, '+').replace(/_/g, '/');
  const raw = atob(b64);
  const out = new Uint8Array(raw.length);
  for (let i = 0; i < raw.length; i++) out[i] = raw.charCodeAt(i);
  return out;
}

export function bytesToB64url(buf: ArrayBuffer | Uint8Array): string {
  const bytes = buf instanceof Uint8Array ? buf : new Uint8Array(buf);
  let bin = '';
  for (let i = 0; i < bytes.length; i++) bin += String.fromCharCode(bytes[i]);
  return btoa(bin).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
}

export async function req<T>(path: string, init?: RequestInit): Promise<T> {
  const { headers: extraHeaders, ...restInit } = init ?? {};
  const mergedHeaders = new Headers({ 'Content-Type': 'application/json' });
  if (extraHeaders) {
    new Headers(extraHeaders).forEach((value, key) => {
      mergedHeaders.set(key, value);
    });
  }
  const res = await fetch(path, {
    ...restInit,
    credentials: 'same-origin',
    headers: mergedHeaders,
  });
  if (!res.ok) {
    const text = await res.text();
    let msg = text;
    try {
      const parsed = JSON.parse(text);
      if (parsed && typeof parsed.error === 'string') msg = parsed.error;
    } catch {
      // keep raw text
    }
    throw new ApiError(res.status, msg || `HTTP ${res.status}`);
  }
  return res.json() as Promise<T>;
}

export const api = {
  state: (signal?: AbortSignal) => req<AdminState>('/api/admin/state', { signal }),
  logout: () => req<{ ok: boolean }>('/api/admin/logout', { method: 'POST' }),
  nodes: (signal?: AbortSignal) =>
    req<{ nodes: NodeRecord[]; pending: PendingEnrollment[] }>('/api/admin/nodes', { signal }),
  updateNode: (
    nodeId: string,
    payload: {
      display_name?: string;
      public_endpoints?: string[];
      labels?: Record<string, string>;
    },
  ) =>
    req<{ node: NodeRecord }>(`/api/admin/nodes/${encodeURIComponent(nodeId)}`, {
      method: 'PATCH',
      body: JSON.stringify(payload),
    }),
  revokeNode: (nodeId: string) =>
    req<{ ok: boolean }>(`/api/admin/nodes/${encodeURIComponent(nodeId)}`, {
      method: 'DELETE',
    }),
  joinTokens: (signal?: AbortSignal) =>
    req<{ tokens: JoinTokenRecord[]; upgrade_command: string }>('/api/admin/join-tokens', {
      signal,
    }),
  createJoinToken: (payload: {
    label?: string;
    display_name?: string;
    labels?: Record<string, string>;
    public_endpoints?: string[];
    max_uses?: number;
    ttl_minutes?: number;
  }) =>
    req<CreateJoinTokenResponse>('/api/admin/join-tokens', {
      method: 'POST',
      body: JSON.stringify(payload),
    }),
  revokeJoinToken: (tokenId: string) =>
    req<{ ok: boolean }>(`/api/admin/join-tokens/${encodeURIComponent(tokenId)}`, {
      method: 'DELETE',
    }),
  getEnrollment: (id: string, signal?: AbortSignal) =>
    req<PendingEnrollment>(`/api/admin/enrollments/${encodeURIComponent(id)}`, { signal }),
  decideEnrollment: (
    id: string,
    body: {
      approve: boolean;
      display_name?: string;
      labels?: Record<string, string>;
      public_endpoints?: string[];
    },
  ) =>
    req<{ ok: boolean; node?: NodeRecord }>(
      `/api/admin/enrollments/${encodeURIComponent(id)}/decide`,
      { method: 'POST', body: JSON.stringify(body) },
    ),
  passkeys: (signal?: AbortSignal) =>
    req<{ passkeys: PasskeyRecord[] }>('/api/admin/passkeys', { signal }),
  deletePasskey: (credentialId: string) =>
    req<{ ok: boolean }>(`/api/admin/passkeys/${encodeURIComponent(credentialId)}`, {
      method: 'DELETE',
    }),

  async registerPasskey(label: string, bootstrapToken?: string): Promise<void> {
    if (!window.PublicKeyCredential) {
      throw new Error('Passkeys (WebAuthn) require HTTPS or localhost in a supported browser.');
    }
    const start = await req<{
      challenge_id: string;
      challenge: string;
      rp_id: string;
      rp_name: string;
      user_id: string;
      exclude_ids: string[];
      user_verification?: UserVerificationRequirement;
    }>('/api/webauthn/register/start', {
      method: 'POST',
      body: JSON.stringify({ label, bootstrap_token: bootstrapToken || null }),
    });

    const userVerification: UserVerificationRequirement =
      start.user_verification === 'preferred' ? 'preferred' : 'required';

    const cred = (await navigator.credentials.create({
      publicKey: {
        challenge: b64urlToBytes(start.challenge) as BufferSource,
        rp: { id: start.rp_id, name: start.rp_name },
        user: {
          id: b64urlToBytes(start.user_id) as BufferSource,
          name: 'owner',
          displayName: 'NyaTerminal Owner',
        },
        pubKeyCredParams: [
          { type: 'public-key', alg: -7 }, // ES256
          { type: 'public-key', alg: -8 }, // EdDSA
        ],
        authenticatorSelection: {
          residentKey: 'preferred',
          userVerification,
        },
        excludeCredentials: start.exclude_ids.map((id) => ({
          type: 'public-key' as const,
          id: b64urlToBytes(id) as BufferSource,
        })),
        timeout: 60000,
        attestation: 'none',
      },
    })) as PublicKeyCredential | null;

    if (!cred) throw new Error('Passkey creation cancelled');
    const resp = cred.response as AuthenticatorAttestationResponse;

    await req<{ ok: boolean }>('/api/webauthn/register/finish', {
      method: 'POST',
      body: JSON.stringify({
        challenge_id: start.challenge_id,
        label,
        credential_id: bytesToB64url(cred.rawId),
        client_data_json: bytesToB64url(resp.clientDataJSON),
        attestation_object: bytesToB64url(resp.attestationObject),
      }),
    });
  },

  async loginPasskey(): Promise<void> {
    if (!window.PublicKeyCredential) {
      throw new Error('Passkeys (WebAuthn) require HTTPS or localhost in a supported browser.');
    }
    const start = await req<{
      challenge_id: string;
      challenge: string;
      rp_id: string;
      allow_ids: string[];
      user_verification?: UserVerificationRequirement;
    }>('/api/webauthn/login/start', {
      method: 'POST',
      body: JSON.stringify({}),
    });

    const userVerification: UserVerificationRequirement =
      start.user_verification === 'preferred' ? 'preferred' : 'required';

    const cred = (await navigator.credentials.get({
      publicKey: {
        challenge: b64urlToBytes(start.challenge) as BufferSource,
        rpId: start.rp_id,
        allowCredentials: start.allow_ids.map((id) => ({
          type: 'public-key' as const,
          id: b64urlToBytes(id) as BufferSource,
        })),
        userVerification,
        timeout: 60000,
      },
    })) as PublicKeyCredential | null;

    if (!cred) throw new Error('Passkey sign-in cancelled');
    const resp = cred.response as AuthenticatorAssertionResponse;

    await req<{ ok: boolean }>('/api/webauthn/login/finish', {
      method: 'POST',
      body: JSON.stringify({
        challenge_id: start.challenge_id,
        credential_id: bytesToB64url(cred.rawId),
        client_data_json: bytesToB64url(resp.clientDataJSON),
        authenticator_data: bytesToB64url(resp.authenticatorData),
        signature: bytesToB64url(resp.signature),
      }),
    });
  },
};
