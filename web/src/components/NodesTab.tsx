import React from 'react';
import type { NodeRecord, PendingEnrollment } from '../api';
import { formatTime, normalizeVer } from '../utils';

interface NodesTabProps {
  nodes: NodeRecord[];
  pending: PendingEnrollment[];
  upgradeCommand: string;
  copiedKey: string | null;
  busy: boolean;
  onCopy: (key: string, text: string) => void;
  onOpenInstall: () => void;
  onDecide: (id: string, approve: boolean, customName?: string) => Promise<void>;
  onEditNode: (node: NodeRecord) => void;
  onRequestRevokeNode: (node: NodeRecord) => void;
}

export function NodesTab({
  nodes,
  pending,
  upgradeCommand,
  copiedKey,
  busy,
  onCopy,
  onOpenInstall,
  onDecide,
  onEditNode,
  onRequestRevokeNode,
}: NodesTabProps) {
  return (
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
                  <code>{p.node_id}</code> · {p.platform} · {p.dual_fingerprint || p.fingerprint}
                </div>
                <div className="row" style={{ marginTop: 12 }}>
                  <button
                    className="btn primary"
                    disabled={busy}
                    onClick={() => void onDecide(p.enrollment_id, true, p.display_name)}
                  >
                    Approve
                  </button>
                  <button
                    className="btn danger"
                    disabled={busy}
                    onClick={() => void onDecide(p.enrollment_id, false)}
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
            <button className="btn primary" disabled={busy} onClick={onOpenInstall}>
              + Install / Add Host
            </button>
            {upgradeCommand && (
              <button
                className="btn"
                onClick={() => onCopy('upgrade-top', upgradeCommand)}
              >
                {copiedKey === 'upgrade-top' ? 'Copied Upgrade Cmd!' : 'Copy Upgrade Command'}
              </button>
            )}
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
              return (
                <div className="card" key={node.node_id}>
                  <div className="card-head">
                    <div>
                      <span className={node.online ? 'dot online' : 'dot offline'} />
                      <strong>{node.display_name}</strong>
                    </div>
                    <div className="row compact">
                      {node.version && <span className="pill">v{nodeVer}</span>}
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
                    <button className="btn" disabled={busy} onClick={() => onEditNode(node)}>
                      Configure
                    </button>
                    {node.capabilities.host && upgradeCommand && (
                      <button
                        className="btn"
                        onClick={() => onCopy(`upg-${node.node_id}`, upgradeCommand)}
                      >
                        {copiedKey === `upg-${node.node_id}` ? 'Copied!' : 'Copy Upgrade Cmd'}
                      </button>
                    )}
                    <button
                      className="btn danger"
                      disabled={busy}
                      onClick={() => onRequestRevokeNode(node)}
                    >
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
  );
}
