import type { JoinTokenRecord } from './api';

export function formatTime(unix: number): string {
  if (!unix) return 'Never';
  return new Date(unix * 1000).toLocaleString();
}

export function normalizeVer(v: string | null | undefined): string {
  if (!v) return '';
  return v.trim().replace(/^v/, '');
}

export function tokenStatus(
  t: JoinTokenRecord,
  nowUnixSec: number = Math.floor(Date.now() / 1000),
): { text: string; kind: 'ok' | 'warn' | 'danger' | '' } {
  if (t.revoked) return { text: 'Revoked', kind: 'danger' };
  if (t.used_count >= t.max_uses) return { text: 'Used', kind: '' };
  if (t.expires_at <= nowUnixSec) return { text: 'Expired', kind: 'warn' };
  return { text: 'Active', kind: 'ok' };
}

export function parseEndpointLines(text: string): string[] {
  return text
    .split(/\r?\n/)
    .map((s) => s.trim())
    .filter(Boolean);
}

export function parseKeyValueLines(text: string): Record<string, string> {
  const labels: Record<string, string> = {};
  for (const line of text.split(/\r?\n/)) {
    const trimmed = line.trim();
    if (!trimmed) continue;
    const eq = trimmed.indexOf('=');
    if (eq > 0) {
      const key = trimmed.slice(0, eq).trim();
      const val = trimmed.slice(eq + 1).trim();
      if (key) labels[key] = val;
    }
  }
  return labels;
}
