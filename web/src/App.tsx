import React, { useEffect, useState } from 'react';
import {
  api,
  AdminState,
  CreateJoinTokenResponse,
  JoinTokenRecord,
  NodeRecord,
  PasskeyRecord,
  PendingEnrollment,
} from './api';

type Tab = 'nodes' | 'install' | 'passkeys';

function formatTime(unix: number): string {
  if (!unix) return 'Never';
  return new Date(unix * 1000).toLocaleString();
}

function normalizeVer(v: string | null | undefined): string {
  if (!v) return '';
  return v.trim().replace(/^v/, '');
}

function tokenStatus(t: JoinTokenRecord): { text: string; kind: 'ok' | 'warn' | 'danger' | '' } {
  if (t.revoked) return { text: 'Revoked', kind: 'danger' };
  if (t.used_count >= t.max_uses) return { text: 'Used', kind: '' };
  if (t.expires_at <= Math.floor(Date.now() / 1000)) return { text: 'Expired', kind: 'warn' };
  return { text: 'Active', kind: 'ok' };
}

export function App() {
  const [state, setState] = useState<AdminState | null>(null);
  const [tab, setTab] = useState<Tab>('nodes');
  const [nodes, setNodes] = useState<NodeRecord[]>([]);
  const [pending, setPending] = useState<PendingEnrollment[]>([]);
  const [tokens, setTokens] = useState<JoinTokenRecord[]>([]);
  const [passkeys, setPasskeys] = useState<PasskeyRecord[]>([]);
  const [error, setError] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);
  const [copiedKey, setCopiedKey] = useState<string | null>(null);

  // Install script / Join Token form
  const [tokName, setTokName] = useState('');
  const [tokGroup, setTokGroup] = useState('');
  const [tokLabel, setTokLabel] = useState('');
  const [tokPublicEps, setTokPublicEps] = useState('');
  const [tokMaxUses, setTokMaxUses] = useState('1');
  const [tokTtlMinutes, setTokTtlMinutes] = useState('30');
  const [issuedToken, setIssuedToken] = useState<CreateJoinTokenResponse | null>(null);

  // Bootstrap form
  const [bootstrapToken, setBootstrapToken] = useState('');
  const [keyLabel, setKeyLabel] = useState('Primary Passkey');

  // Deep-link approval (?id=...)
  const params = new URLSearchParams(window.location.search);
  const approveId = window.location.pathname.startsWith('/approve') ? params.get('id') : null;
  const [enrollment, setEnrollment] = useState<PendingEnrollment | null>(null);
  const [approveName, setApproveName] = useState('');
  const [approveGroup, setApproveGroup] = useState('');
  const [approveDone, setApproveDone] = useState<string | null>(null);

  // Node edit modal state
  const [editing, setEditing] = useState<NodeRecord | null>(null);
  const [editName, setEditName] = useState('');
  const [editPublic, setEditPublic] = useState('');
  const [editLabelsText, setEditLabelsText] = useState('');

  const refreshState = async () => {
    try {
      const s = await api.state();
      setState(s);
      if (s.authenticated) {
        const [{ nodes: n, pending: p }, { passkeys: pk }, { tokens: jt }] = await Promise.all([
          api.nodes(),
          api.passkeys(),
          api.joinTokens(),
        ]);
        setNodes(n);
        setPending(p);
        setPasskeys(pk);
        setTokens(jt);
        if (approveId) {
          try {
            const e = await api.getEnrollment(approveId);
            setEnrollment(e);
            setApproveName(e.display_name);
          } catch (err) {
            setError((err as Error).message);
          }
        }
      }
    } catch (err) {
      setError((err as Error).message);
    }
  };

  useEffect(() => {
    refreshState();
    const timer = setInterval(() => {
      if (state?.authenticated && !editing) {
        api.nodes().then((d) => {
          setNodes(d.nodes);
          setPending(d.pending);
        }).catch(() => {});
      }
    }, 4000);
    return () => clearInterval(timer);
  }, [state?.authenticated, editing]);

  const handleBootstrap = async (e: React.FormEvent) => {
    e.preventDefault();
    setError(null);
    setBusy(true);
    try {
      await api.registerPasskey(keyLabel || 'Owner Passkey', bootstrapToken.trim());
      await refreshState();
    } catch (err) {
      setError((err as Error).message);
    } finally {
      setBusy(false);
    }
  };

  const handleLogin = async () => {
    setError(null);
    setBusy(true);
    try {
      await api.loginPasskey();
      await refreshState();
    } catch (err) {
      setError((err as Error).message);
    } finally {
      setBusy(false);
    }
  };

  const handleDecide = async (id: string, approve: boolean, customName?: string, group?: string) => {
    setError(null);
    setBusy(true);
    try {
      const labels: Record<string, string> = {};
      if (group?.trim()) labels['nyaterminal.group'] = group.trim();
      await api.decideEnrollment(id, {
        approve,
        display_name: customName?.trim() || undefined,
        labels: Object.keys(labels).length ? labels : undefined,
      });
      if (approveId === id) {
        setApproveDone(approve ? 'Device approved! You can return to the terminal or app.' : 'Request rejected.');
      }
      await refreshState();
    } catch (err) {
      setError((err as Error).message);
    } finally {
      setBusy(false);
    }
  };

  const openEdit = (node: NodeRecord) => {
    setEditing(node);
    setEditName(node.display_name);
    setEditPublic(node.public_endpoints.join('\n'));
    setEditLabelsText(
      Object.entries(node.labels)
        .map(([k, v]) => `${k}=${v}`)
        .join('\n'),
    );
  };

  const saveEdit = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!editing) return;
    setError(null);
    setBusy(true);
    try {
      const publicEndpoints = editPublic
        .split(/\r?\n/)
        .map((s) => s.trim())
        .filter(Boolean);
      const labels: Record<string, string> = {};
      for (const line of editLabelsText.split(/\r?\n/)) {
        const trimmed = line.trim();
        if (!trimmed) continue;
        const eq = trimmed.indexOf('=');
        if (eq > 0) {
          labels[trimmed.slice(0, eq).trim()] = trimmed.slice(eq + 1).trim();
        }
      }
      await api.updateNode(editing.node_id, {
        display_name: editName.trim() || editing.display_name,
        public_endpoints: publicEndpoints,
        labels,
      });
      setEditing(null);
      await refreshState();
    } catch (err) {
      setError((err as Error).message);
    } finally {
      setBusy(false);
    }
  };

  const copyText = async (key: string, text: string) => {
    try {
      await navigator.clipboard.writeText(text);
      setCopiedKey(key);
      setTimeout(() => setCopiedKey((cur) => (cur === key ? null : cur)), 1800);
    } catch {
      setError('Clipboard copy failed; select and copy the command manually.');
    }
  };

  const handleIssueToken = async (e: React.FormEvent) => {
    e.preventDefault();
    setError(null);
    setBusy(true);
    try {
      const labels: Record<string, string> = {};
      if (tokGroup.trim()) labels['nyaterminal.group'] = tokGroup.trim();
      const publicEndpoints = tokPublicEps
        .split(/\r?\n/)
        .map((s) => s.trim())
        .filter(Boolean);
      const created = await api.createJoinToken({
        label: tokLabel.trim() || undefined,
        display_name: tokName.trim() || undefined,
        labels: Object.keys(labels).length ? labels : undefined,
        public_endpoints: publicEndpoints.length ? publicEndpoints : undefined,
        max_uses: Math.max(1, Number.parseInt(tokMaxUses, 10) || 1),
        ttl_minutes: Math.max(1, Number.parseInt(tokTtlMinutes, 10) || 30),
      });
      setIssuedToken(created);
      await refreshState();
    } catch (err) {
      setError((err as Error).message);
    } finally {
      setBusy(false);
    }
  };

  const revokeJoinToken = async (tokenId: string) => {
    setError(null);
    setBusy(true);
    try {
      await api.revokeJoinToken(tokenId);
      await refreshState();
    } catch (err) {
      setError((err as Error).message);
    } finally {
      setBusy(false);
    }
  };

  const revokeNode = async (node: NodeRecord) => {
    if (!confirm(`Revoke "${node.display_name}" (${node.node_id})? It will be disconnected immediately.`)) {
      return;
    }
    setError(null);
    setBusy(true);
    try {
      await api.revokeNode(node.node_id);
      await refreshState();
    } catch (err) {
      setError((err as Error).message);
    } finally {
      setBusy(false);
    }
  };

  if (!state) {
    return (
      <div className="shell center">
        <div className="card">Connecting to NyaTerminal Relay…</div>
      </div>
    );
  }

  if (!state.initialized) {
    return (
      <div className="shell center">
        <form className="card auth-card" onSubmit={handleBootstrap}>
          <h1>NyaTerminal Relay</h1>
          <p className="muted">
            First-time setup. Enter the bootstrap token printed in <code>nyaterminal-relay</code> logs to bind your owner Passkey.
          </p>
          {error && <div className="alert">{error}</div>}
          <label>
            Bootstrap Token
            <input
              type="password"
              value={bootstrapToken}
              onChange={(e) => setBootstrapToken(e.target.value)}
              placeholder="Paste token from server stdout"
              required
            />
          </label>
          <label>
            Passkey Name
            <input
              type="text"
              value={keyLabel}
              onChange={(e) => setKeyLabel(e.target.value)}
              placeholder="MacBook Touch ID"
              required
            />
          </label>
          <button className="btn primary" type="submit" disabled={busy}>
            {busy ? 'Registering…' : 'Register Owner Passkey'}
          </button>
        </form>
      </div>
    );
  }

  if (!state.authenticated) {
    return (
      <div className="shell center">
        <div className="card auth-card">
          <h1>NyaTerminal Relay</h1>
          <p className="muted">
            {approveId
              ? 'Sign in with your Passkey to review and approve the connecting device.'
              : 'Zero-storage E2EE blind relay. Sign in with your Passkey to manage approved nodes.'}
          </p>
          {error && <div className="alert">{error}</div>}
          <button className="btn primary" onClick={handleLogin} disabled={busy}>
            {busy ? 'Waiting for Passkey…' : 'Sign in with Passkey'}
          </button>
        </div>
      </div>
    );
  }

  if (approveId && (enrollment || approveDone)) {
    return (
      <div className="shell center">
        <div className="card auth-card">
          <h1>Approve Device</h1>
          {error && <div className="alert">{error}</div>}
          {approveDone ? (
            <>
              <div className="success">{approveDone}</div>
              <button
                className="btn"
                onClick={() => {
                  window.history.pushState({}, '', '/');
                  window.location.reload();
                }}
              >
                Open Node Dashboard
              </button>
            </>
          ) : enrollment ? (
            <>
              <div className="code-box">{enrollment.verification_code}</div>
              <dl className="meta">
                <dt>Node ID</dt>
                <dd><code>{enrollment.node_id}</code></dd>
                <dt>Platform</dt>
                <dd>{enrollment.platform}</dd>
                <dt>Capabilities</dt>
                <dd>
                  {enrollment.capabilities.host && <span className="pill">Host</span>}
                  {enrollment.capabilities.client && <span className="pill">Client</span>}
                </dd>
                <dt>Key Fingerprint</dt>
                <dd><code>{enrollment.fingerprint}</code></dd>
              </dl>
              <label>
                Display Name
                <input value={approveName} onChange={(e) => setApproveName(e.target.value)} />
              </label>
              <label>
                Group Label (optional)
                <input
                  value={approveGroup}
                  onChange={(e) => setApproveGroup(e.target.value)}
                  placeholder="e.g. Work, HomeLab"
                />
              </label>
              <div className="row">
                <button
                  className="btn primary"
                  disabled={busy || enrollment.status !== 'pending'}
                  onClick={() => handleDecide(enrollment.enrollment_id, true, approveName, approveGroup)}
                >
                  Approve Node
                </button>
                <button
                  className="btn danger"
                  disabled={busy || enrollment.status !== 'pending'}
                  onClick={() => handleDecide(enrollment.enrollment_id, false)}
                >
                  Reject
                </button>
              </div>
            </>
          ) : null}
        </div>
      </div>
    );
  }

  return (
    <div className="shell">
      <header className="topbar">
        <div>
          <h1>NyaTerminal Relay</h1>
          <span className="muted">
            {state.online_nodes}/{state.total_nodes} online · {state.relay_version} (proto v
            {state.protocol_version}) · Target Daemon {state.recommended_daemon_version}
          </span>
        </div>
        <div className="row">
          <button className={tab === 'nodes' ? 'btn primary' : 'btn'} onClick={() => setTab('nodes')}>
            Nodes ({nodes.length})
          </button>
          <button
            className={tab === 'install' ? 'btn primary' : 'btn'}
            onClick={() => setTab('install')}
          >
            Install &amp; Upgrade ({tokens.filter((t) => tokenStatus(t).text === 'Active').length})
          </button>
          <button className={tab === 'passkeys' ? 'btn primary' : 'btn'} onClick={() => setTab('passkeys')}>
            Passkeys ({passkeys.length})
          </button>
          <button
            className="btn"
            onClick={async () => {
              await api.logout();
              await refreshState();
            }}
          >
            Sign Out
          </button>
        </div>
      </header>

      {error && <div className="alert">{error}</div>}

      {tab === 'nodes' && (
        <>
          {pending.length > 0 && (
            <section className="section">
              <h2>Pending Approval ({pending.length})</h2>
              <div className="grid">
                {pending.map((p) => (
                  <div className="card" key={p.enrollment_id}>
                    <div className="card-head">
                      <strong>{p.display_name}</strong>
                      <span className="pill warn">{p.verification_code}</span>
                    </div>
                    <div className="muted small">
                      <code>{p.node_id}</code> · {p.platform} · {p.fingerprint}
                    </div>
                    <div className="row" style={{ marginTop: 12 }}>
                      <button
                        className="btn primary"
                        disabled={busy}
                        onClick={() => handleDecide(p.enrollment_id, true, p.display_name)}
                      >
                        Approve
                      </button>
                      <button
                        className="btn danger"
                        disabled={busy}
                        onClick={() => handleDecide(p.enrollment_id, false)}
                      >
                        Reject
                      </button>
                    </div>
                  </div>
                ))}
              </div>
            </section>
          )}

          <section className="section">
            <div className="card-head" style={{ marginBottom: 12 }}>
              <h2 style={{ margin: 0 }}>Approved Nodes</h2>
              <div className="row">
                <button className="btn primary" onClick={() => setTab('install')}>
                  + Install / Add Host
                </button>
                <button
                  className="btn"
                  onClick={() => copyText('upgrade-top', state.upgrade_command)}
                >
                  {copiedKey === 'upgrade-top' ? 'Copied Upgrade Cmd!' : 'Copy Upgrade Command'}
                </button>
              </div>
            </div>
            {nodes.length === 0 ? (
              <div className="card muted">
                No nodes approved yet. Open <strong>Install &amp; Upgrade</strong> to generate a
                pre-authorized <code>curl | sh</code> install command for any Linux/macOS host, or
                connect from the Mac/iOS client app.
              </div>
            ) : (
              <div className="grid">
                {nodes.map((node) => {
                  const nodeVer = normalizeVer(node.version);
                  const targetVer = normalizeVer(state.recommended_daemon_version);
                  const isOutdated =
                    node.capabilities.host &&
                    Boolean(nodeVer) &&
                    Boolean(targetVer) &&
                    targetVer !== 'latest' &&
                    nodeVer !== targetVer;
                  return (
                    <div className="card" key={node.node_id}>
                      <div className="card-head">
                        <div>
                          <span className={node.online ? 'dot online' : 'dot offline'} />
                          <strong>{node.display_name}</strong>
                        </div>
                        <div className="row compact">
                          {node.version && <span className="pill">v{nodeVer}</span>}
                          {isOutdated && <span className="pill warn">Outdated</span>}
                          {node.relay_carrier && (
                            <span className="pill">{node.relay_carrier.toUpperCase()}</span>
                          )}
                          {node.capabilities.host && <span className="pill">Host</span>}
                          {node.capabilities.client && <span className="pill">Client</span>}
                        </div>
                      </div>
                      <div className="muted small">
                        <code>{node.node_id}</code> · {node.platform} · Last seen:{' '}
                        {formatTime(node.last_seen_unix)}
                      </div>
                      {node.lan_endpoints.length > 0 && (
                        <div className="small">
                          LAN: <code>{node.lan_endpoints.join(', ')}</code>
                        </div>
                      )}
                      {node.public_endpoints.length > 0 && (
                        <div className="small">
                          Public Override: <code>{node.public_endpoints.join(', ')}</code>
                        </div>
                      )}
                      {Object.keys(node.labels).length > 0 && (
                        <div className="labels">
                          {Object.entries(node.labels).map(([k, v]) => (
                            <span className="pill" key={k}>
                              {k}={v}
                            </span>
                          ))}
                        </div>
                      )}
                      <div className="row" style={{ marginTop: 12 }}>
                        <button className="btn" onClick={() => openEdit(node)}>
                          Configure
                        </button>
                        {isOutdated && (
                          <button
                            className="btn"
                            onClick={() => copyText(`upg-${node.node_id}`, state.upgrade_command)}
                          >
                            {copiedKey === `upg-${node.node_id}` ? 'Copied!' : 'Copy Upgrade Cmd'}
                          </button>
                        )}
                        <button className="btn danger" onClick={() => revokeNode(node)}>
                          Revoke
                        </button>
                      </div>
                    </div>
                  );
                })}
              </div>
            )}
          </section>
        </>
      )}

      {tab === 'install' && (
        <>
          <section className="section">
            <h2>Generate Host Install &amp; Authorization Command</h2>
            <form className="card" onSubmit={handleIssueToken}>
              <p className="muted small" style={{ marginTop: 0 }}>
                Generates a short-lived pre-authorized join token. The host generates its own E2EE
                keypair locally, downloads <code>nyaterminald</code> ({state.recommended_daemon_version})
                from <code>{state.github_repo}</code> with SHA-256 verification, authorizes
                automatically, and starts as a persistent service.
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
                    onClick={() => copyText('issued-install', issuedToken.install_command)}
                  >
                    {copiedKey === 'issued-install' ? 'Copied!' : 'Copy Install Command'}
                  </button>
                  <button
                    className="btn"
                    onClick={() => copyText('issued-token', issuedToken.token)}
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
                <strong>Upgrade Existing Hosts to {state.recommended_daemon_version}</strong>
                <span className="pill">Preserves Live PTYs</span>
              </div>
              <p className="muted small">
                Run this on any already-authorized host. No join token is required — the script
                downloads <code>{state.recommended_daemon_version}</code> from{' '}
                <code>{state.download_base_url}</code>, verifies SHA-256, and triggers in-place{' '}
                <code>execv</code> hot upgrade without interrupting running shells or AI agents.
              </p>
              <div className="cmd-box">{state.upgrade_command}</div>
              <div className="row">
                <button
                  className="btn primary"
                  onClick={() => copyText('upgrade-card', state.upgrade_command)}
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
                            onClick={() => revokeJoinToken(t.token_id)}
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
      )}

      {tab === 'passkeys' && (
        <section className="section">
          <div className="card-head" style={{ marginBottom: 12 }}>
            <h2>Registered Passkeys</h2>
            <button
              className="btn primary"
              disabled={busy}
              onClick={async () => {
                const label = prompt('Name for this backup Passkey:', 'Backup Device');
                if (!label) return;
                setError(null);
                setBusy(true);
                try {
                  await api.registerPasskey(label);
                  await refreshState();
                } catch (err) {
                  setError((err as Error).message);
                } finally {
                  setBusy(false);
                }
              }}
            >
              Add Backup Passkey
            </button>
          </div>
          <div className="grid">
            {passkeys.map((pk) => (
              <div className="card" key={pk.credential_id}>
                <div className="card-head">
                  <strong>{pk.label}</strong>
                  <button
                    className="btn danger"
                    disabled={passkeys.length <= 1 || busy}
                    onClick={async () => {
                      await api.deletePasskey(pk.credential_id);
                      await refreshState();
                    }}
                  >
                    Delete
                  </button>
                </div>
                <div className="muted small">
                  Created: {formatTime(pk.created_at)} · Last used: {formatTime(pk.last_used_at)}
                </div>
              </div>
            ))}
          </div>
        </section>
      )}

      {editing && (
        <div className="modal-backdrop" onClick={() => setEditing(null)}>
          <form className="card modal" onClick={(e) => e.stopPropagation()} onSubmit={saveEdit}>
            <h2>Configure {editing.display_name}</h2>
            <label>
              Display Name
              <input value={editName} onChange={(e) => setEditName(e.target.value)} required />
            </label>
            <label>
              Public Direct Endpoints (optional, one host:port per line)
              <textarea
                rows={3}
                value={editPublic}
                onChange={(e) => setEditPublic(e.target.value)}
                placeholder="e.g. 203.0.113.10:7740"
              />
            </label>
            <label>
              Node Labels (key=value per line)
              <textarea
                rows={4}
                value={editLabelsText}
                onChange={(e) => setEditLabelsText(e.target.value)}
                placeholder={'nyaterminal.group=Work\nnyaterminal.order=1'}
              />
            </label>
            <div className="row">
              <button className="btn primary" type="submit" disabled={busy}>
                Save
              </button>
              <button className="btn" type="button" onClick={() => setEditing(null)}>
                Cancel
              </button>
            </div>
          </form>
        </div>
      )}
    </div>
  );
}
