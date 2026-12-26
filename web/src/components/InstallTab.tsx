import React, { useState } from 'react';
import type { CreateJoinTokenResponse, JoinTokenRecord } from '../api';
import { formatTime, parseEndpointLines, tokenStatus } from '../utils';

interface InstallTabProps {
  defaultUpdateSource: string;
  upgradeCommand: string;
  tokens: JoinTokenRecord[];
  issuedToken: CreateJoinTokenResponse | null;
  copiedKey: string | null;
  busy: boolean;
  onCopy: (key: string, text: string) => void;
  onIssueToken: (payload: {
    label?: string;
    display_name?: string;
    labels?: Record<string, string>;
    public_endpoints?: string[];
    max_uses: number;
    ttl_minutes: number;
  }) => Promise<void>;
  onRequestRevokeToken: (token: JoinTokenRecord) => void;
}

export function InstallTab({
  defaultUpdateSource,
  upgradeCommand,
  tokens,
  issuedToken,
  copiedKey,
  busy,
  onCopy,
  onIssueToken,
  onRequestRevokeToken,
}: InstallTabProps) {
  const [tokName, setTokName] = useState('');
  const [tokGroup, setTokGroup] = useState('');
  const [tokLabel, setTokLabel] = useState('');
  const [tokPublicEps, setTokPublicEps] = useState('');
  const [tokMaxUses, setTokMaxUses] = useState('1');
  const [tokTtlMinutes, setTokTtlMinutes] = useState('30');

  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault();
    const labels: Record<string, string> = {};
    if (tokGroup.trim()) labels['nyaterminal.group'] = tokGroup.trim();
    const publicEndpoints = parseEndpointLines(tokPublicEps);
    await onIssueToken({
      label: tokLabel.trim() || undefined,
      display_name: tokName.trim() || undefined,
      labels: Object.keys(labels).length ? labels : undefined,
      public_endpoints: publicEndpoints.length ? publicEndpoints : undefined,
      max_uses: Math.max(1, Number.parseInt(tokMaxUses, 10) || 1),
      ttl_minutes: Math.max(1, Number.parseInt(tokTtlMinutes, 10) || 30),
    });
  };

  return (
    <>
      <section className="section">
        <h2>Generate Host Install &amp; Authorization Command</h2>
        <form className="card" onSubmit={(e) => void handleSubmit(e)}>
          <p className="muted small" style={{ marginTop: 0 }}>
            Generates a short-lived pre-authorized join token. The host generates its own E2EE
            keypair locally, downloads the latest <code>nyaterminald</code> from the signed release
            channel (source: <code>{defaultUpdateSource}</code>) with Relay-verified Ed25519 +
            SHA-256 verification, authorizes automatically, and starts as a persistent service.
          </p>
          <div className="form-grid" style={{ marginTop: 12 }}>
            <label>
              Host Display Name (optional, defaults to hostname)
              <input
                value={tokName}
                onChange={(e) => setTokName(e.target.value)}
                placeholder="e.g. prod-api-01"
              />
            </label>
            <label>
              Group Label (optional)
              <input
                value={tokGroup}
                onChange={(e) => setTokGroup(e.target.value)}
                placeholder="e.g. Work, HomeLab"
              />
            </label>
            <label>
              Max Uses (1 = single host)
              <input
                type="number"
                min={1}
                max={1000}
                value={tokMaxUses}
                onChange={(e) => setTokMaxUses(e.target.value)}
              />
            </label>
            <label>
              Expires In (minutes)
              <input
                type="number"
                min={1}
                max={43200}
                value={tokTtlMinutes}
                onChange={(e) => setTokTtlMinutes(e.target.value)}
              />
            </label>
            <label>
              Token Note (optional)
              <input
                value={tokLabel}
                onChange={(e) => setTokLabel(e.target.value)}
                placeholder="e.g. Tokyo VPS onboarding"
              />
            </label>
            <label>
              Public Direct Endpoints (optional, one per line)
              <textarea
                rows={2}
                value={tokPublicEps}
                onChange={(e) => setTokPublicEps(e.target.value)}
                placeholder="203.0.113.10:7740"
              />
            </label>
          </div>
          <div className="row" style={{ marginTop: 14 }}>
            <button className="btn primary" type="submit" disabled={busy}>
              {busy ? 'Generating…' : 'Generate Install Command'}
            </button>
          </div>
        </form>

        {issuedToken && (
          <div className="card" style={{ marginTop: 14 }}>
            <div className="card-head">
              <strong>One-Line Install &amp; Authorize Command</strong>
              <span className="pill ok">Shown Once</span>
            </div>
            <div className="muted small">
              Token ID: <code>{issuedToken.record.token_id}</code> · Uses: 0/
              {issuedToken.record.max_uses} · Expires: {formatTime(issuedToken.record.expires_at)}
            </div>
            <div className="cmd-box">{issuedToken.install_command}</div>
            <div className="row">
              <button
                className="btn primary"
                onClick={() => onCopy('issued-install', issuedToken.install_command)}
              >
                {copiedKey === 'issued-install' ? 'Copied!' : 'Copy Install Command'}
              </button>
              <button
                className="btn"
                onClick={() => onCopy('issued-token', issuedToken.token)}
              >
                {copiedKey === 'issued-token' ? 'Copied!' : 'Copy Token Only'}
              </button>
            </div>
          </div>
        )}
      </section>

      <section className="section">
        <h2>Zero-Downtime Host Upgrade</h2>
        <div className="card">
          <div className="card-head">
            <strong>Upgrade Existing Hosts to Latest Signed Channel</strong>
            <span className="pill">Preserves Live PTYs</span>
          </div>
          <p className="muted small">
            Run this on any already-authorized host (or click <strong>Update</strong> in the
            macOS/iOS app). It delegates to <code>nyaterminald self-update</code>, verifies the
            Ed25519 channel signature, and performs a zero-downtime <code>execv</code> hot upgrade
            without interrupting running shells or AI agents.
          </p>
          <div className="cmd-box">{upgradeCommand}</div>
          <div className="row">
            <button
              className="btn primary"
              onClick={() => onCopy('upgrade-card', upgradeCommand)}
            >
              {copiedKey === 'upgrade-card' ? 'Copied!' : 'Copy Upgrade Command'}
            </button>
          </div>
        </div>
      </section>

      <section className="section">
        <h2>Issued Join Tokens ({tokens.length})</h2>
        {tokens.length === 0 ? (
          <div className="card muted">No join tokens issued yet.</div>
        ) : (
          <div className="grid">
            {tokens.map((t) => {
              const st = tokenStatus(t);
              return (
                <div className="card" key={t.token_id}>
                  <div className="card-head">
                    <strong>{t.display_name || t.label || t.token_id}</strong>
                    <span className={`pill ${st.kind}`}>{st.text}</span>
                  </div>
                  <div className="muted small">
                    <code>{t.token_id}</code> · Uses: {t.used_count}/{t.max_uses}
                  </div>
                  <div className="muted small">
                    Created: {formatTime(t.created_at)} · Expires: {formatTime(t.expires_at)}
                  </div>
                  {Object.keys(t.labels).length > 0 && (
                    <div className="labels">
                      {Object.entries(t.labels).map(([k, v]) => (
                        <span className="pill" key={k}>
                          {k}={v}
                        </span>
                      ))}
                    </div>
                  )}
                  {st.text === 'Active' && (
                    <div className="row" style={{ marginTop: 10 }}>
                      <button
                        className="btn danger"
                        disabled={busy}
                        onClick={() => onRequestRevokeToken(t)}
                      >
                        Revoke Token
                      </button>
                    </div>
                  )}
                </div>
              );
            })}
          </div>
        )}
      </section>
    </>
  );
}
