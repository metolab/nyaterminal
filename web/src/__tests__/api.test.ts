import { describe, expect, it, vi, afterEach } from 'vitest';
import {
  ApiError,
  b64urlToBytes,
  bytesToB64url,
  isUnauthorizedError,
  req,
} from '../api';
import {
  normalizeVer,
  parseEndpointLines,
  parseKeyValueLines,
  tokenStatus,
} from '../utils';

describe('web api & utils', () => {
  afterEach(() => {
    vi.unstubAllGlobals();
  });

  it('roundtrips base64url bytes cleanly', () => {
    const sample = new Uint8Array([0, 1, 255, 128, 63, 64, 42]);
    const encoded = bytesToB64url(sample);
    expect(encoded).not.toContain('+');
    expect(encoded).not.toContain('/');
    expect(encoded).not.toContain('=');
    expect(Array.from(b64urlToBytes(encoded))).toEqual(Array.from(sample));
  });

  it('preserves Content-Type header and throws typed ApiError on 401', async () => {
    const fetchMock = vi.fn().mockResolvedValue(
      new Response(JSON.stringify({ error: 'unauthorized' }), {
        status: 401,
        headers: { 'Content-Type': 'application/json' },
      }),
    );
    vi.stubGlobal('fetch', fetchMock);

    let caught: unknown;
    try {
      await req('/api/admin/nodes', {
        method: 'POST',
        headers: { 'X-Custom': '1' },
      });
    } catch (e) {
      caught = e;
    }

    expect(caught).toBeInstanceOf(ApiError);
    expect(isUnauthorizedError(caught)).toBe(true);
    expect((caught as ApiError).message).toBe('unauthorized');

    const [, init] = fetchMock.mock.calls[0];
    expect(init.credentials).toBe('same-origin');
    const hdrs = init.headers as Headers;
    expect(hdrs.get('content-type')).toBe('application/json');
    expect(hdrs.get('x-custom')).toBe('1');
  });

  it('parses label & endpoint lines and computes join token status accurately', () => {
    expect(normalizeVer(' v0.4.0 ')).toBe('0.4.0');
    expect(parseEndpointLines(' 1.2.3.4:7740 \n\n  [2001:db8::1]:7740\r\n')).toEqual([
      '1.2.3.4:7740',
      '[2001:db8::1]:7740',
    ]);
    expect(parseKeyValueLines('nyaterminal.group = Prod \n malformed \n env=a=b ')).toEqual({
      'nyaterminal.group': 'Prod',
      env: 'a=b',
    });

    const base = {
      token_id: 'jtk_1',
      label: '',
      display_name: null,
      labels: {},
      public_endpoints: [],
      max_uses: 2,
      used_count: 0,
      expires_at: 2000,
      created_at: 1000,
      revoked: false,
    };
    expect(tokenStatus(base, 1500).text).toBe('Active');
    expect(tokenStatus(base, 2000).text).toBe('Expired');
    expect(tokenStatus({ ...base, used_count: 2 }, 1500).text).toBe('Used');
    expect(tokenStatus({ ...base, revoked: true }, 1500).text).toBe('Revoked');
  });
});
