import React, { useCallback, useEffect, useRef, useState } from 'react';
import {
  api,
  AdminState,
  CreateJoinTokenResponse,
  isAbortError,
  isUnauthorizedError,
  JoinTokenRecord,
  NodeRecord,
  PasskeyRecord,
  PendingEnrollment,
} from './api';
import { ApproveView } from './components/ApproveView';
import { AuthView } from './components/AuthView';
import { ConfirmDialogState, ConfirmModal } from './components/ConfirmModal';
import { InstallTab } from './components/InstallTab';
import { NodesTab } from './components/NodesTab';
import { PasskeysTab } from './components/PasskeysTab';
import { normalizeVer, parseEndpointLines, parseKeyValueLines, tokenStatus } from './utils';

type Tab = 'nodes' | 'install' | 'passkeys';

function readApproveIdFromUrl(): string | null {
  const params = new URLSearchParams(window.location.search);
  return window.location.pathname.startsWith('/approve') ? params.get('id') : null;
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
  const [issuedToken, setIssuedToken] = useState<CreateJoinTokenResponse | null>(null);

  // Deep-link approval (?id=...)
  const [approveId, setApproveId] = useState<string | null>(() => readApproveIdFromUrl());
  const [enrollment, setEnrollment] = useState<PendingEnrollment | null>(null);
  const [approveDone, setApproveDone] = useState<string | null>(null);

  // Node edit modal state
  const [editing, setEditing] = useState<NodeRecord | null>(null);
  const [editName, setEditName] = useState('');
  const [editPublic, setEditPublic] = useState('');
  const [editLabelsText, setEditLabelsText] = useState('');

  // Custom non-blocking confirm / prompt dialog
  const [confirmDialog, setConfirmDialog] = useState<ConfirmDialogState | null>(null);
  const copyTimerRef = useRef<number | null>(null);
  const authenticatedRef = useRef(false);

  const wipeSensitiveState = useCallback(() => {
    setNodes([]);
    setPending([]);
    setTokens([]);
    setPasskeys([]);
    setIssuedToken(null);
    setEnrollment(null);
    setEditing(null);
    setConfirmDialog(null);
  }, []);

  const handleApiError = useCallback(
    (err: unknown) => {
      if (isAbortError(err)) return;
      if (isUnauthorizedError(err)) {
        if (authenticatedRef.current) {
          authenticatedRef.current = false;
          wipeSensitiveState();
          setState((prev) =>
            prev
              ? {
                  initialized: prev.initialized,
                  authenticated: false,
                  allow_uv_preferred: prev.allow_uv_preferred,
                }
              : prev,
          );
          setError('Session expired or revoked. Please sign in with your Passkey again.');
        } else {
          setError((err as Error).message || 'Authentication failed');
        }
        return;
      }
      setError((err as Error).message || 'Request failed');
    },
    [wipeSensitiveState],
  );

  const refreshState = useCallback(
    async (signal?: AbortSignal) => {
      try {
        const s = await api.state(signal);
        authenticatedRef.current = s.authenticated;
        setState(s);
        if (!s.authenticated) {
          wipeSensitiveState();
          return;
        }
        const [{ nodes: n, pending: p }, { passkeys: pk }, { tokens: jt }] = await Promise.all([
          api.nodes(signal),
          api.passkeys(signal),
          api.joinTokens(signal),
        ]);
        setNodes(n);
        setPending(p);
        setPasskeys(pk);
        setTokens(jt);
        if (approveId) {
          try {
            const e = await api.getEnrollment(approveId, signal);
            setEnrollment(e);
          } catch (err) {
            handleApiError(err);
          }
        }
      } catch (err) {
        handleApiError(err);
      }
    },
    [approveId, handleApiError, wipeSensitiveState],
  );

  useEffect(() => {
    const controller = new AbortController();
    void refreshState(controller.signal);
    return () => {
      controller.abort();
      if (copyTimerRef.current !== null) window.clearTimeout(copyTimerRef.current);
    };
  }, [refreshState]);

  // Abortable recursive setTimeout polling (never overlaps slow requests).
  useEffect(() => {
    if (!state?.authenticated || editing || confirmDialog) return;
    let cancelled = false;
    let timerId: number | null = null;
    let activeController: AbortController | null = null;

    const scheduleNext = () => {
      if (cancelled) return;
      timerId = window.setTimeout(async () => {
        if (cancelled) return;
        activeController = new AbortController();
        try {
          const d = await api.nodes(activeController.signal);
          if (!cancelled) {
            setNodes(d.nodes);
            setPending(d.pending);
          }
        } catch (err) {
          if (!cancelled && isUnauthorizedError(err)) {
            handleApiError(err);
            return;
          }
        }
        scheduleNext();
      }, 4000);
    };

    scheduleNext();
    return () => {
      cancelled = true;
      if (timerId !== null) window.clearTimeout(timerId);
      activeController?.abort();
    };
  }, [state?.authenticated, editing, confirmDialog, handleApiError]);

  const runAction = async (fn: () => Promise<void>) => {
    setError(null);
    setBusy(true);
    try {
      await fn();
    } catch (err) {
      handleApiError(err);
    } finally {
      setBusy(false);
    }
  };

  const handleBootstrap = async (label: string, bootstrapToken: string) => {
    await runAction(async () => {
      await api.registerPasskey(label, bootstrapToken);
      await refreshState();
    });
  };

  const handleLogin = async () => {
    await runAction(async () => {
      await api.loginPasskey();
      await refreshState();
    });
  };

  const handleLogout = async () => {
    await runAction(async () => {
      await api.logout();
      wipeSensitiveState();
      await refreshState();
    });
  };

  const handleDecide = async (
    id: string,
    approve: boolean,
    customName?: string,
    group?: string,
  ) => {
    await runAction(async () => {
      const labels: Record<string, string> = {};
      if (group?.trim()) labels['nyaterminal.group'] = group.trim();
      await api.decideEnrollment(id, {
        approve,
        display_name: customName?.trim() || undefined,
        labels: Object.keys(labels).length ? labels : undefined,
      });
      if (approveId === id) {
        setApproveDone(
          approve
            ? 'Device approved! You can return to the terminal or app.'
            : 'Request rejected.',
        );
      }
      await refreshState();
    });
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
    await runAction(async () => {
      await api.updateNode(editing.node_id, {
        display_name: editName.trim() || editing.display_name,
        public_endpoints: parseEndpointLines(editPublic),
        labels: parseKeyValueLines(editLabelsText),
      });
      setEditing(null);
      await refreshState();
    });
  };

  const copyText = (key: string, text: string) => {
    navigator.clipboard
      .writeText(text)
      .then(() => {
        setCopiedKey(key);
        if (copyTimerRef.current !== null) window.clearTimeout(copyTimerRef.current);
        copyTimerRef.current = window.setTimeout(() => {
          setCopiedKey((cur) => (cur === key ? null : cur));
        }, 1800);
      })
      .catch(() => {
        setError('Clipboard copy failed; select and copy the command manually.');
      });
  };

  if (!state || !state.initialized || !state.authenticated) {
    return (
      <AuthView
        state={state}
        approveId={approveId}
        error={error}
        busy={busy}
        onRetryConnect={() => void runAction(() => refreshState())}
        onBootstrap={handleBootstrap}
        onLogin={handleLogin}
      />
    );
  }

  if (approveId && (enrollment || approveDone)) {
    return (
      <ApproveView
        enrollment={enrollment}
        approveDone={approveDone}
        error={error}
        busy={busy}
        onDecide={handleDecide}
        onOpenDashboard={() => {
          window.history.pushState({}, '', '/');
          setApproveId(null);
          setEnrollment(null);
          setApproveDone(null);
        }}
      />
    );
  }

  const onlineCount = nodes.filter((n) => n.online).length;
  const upgradeCommand = state.upgrade_command ?? '';
  const defaultUpdateSource = state.default_update_source ?? 'auto';

  return (
    <div className="shell">
      <header className="topbar">
        <div>
          <h1>NyaTerminal Relay</h1>
          <span className="muted">
            {onlineCount}/{nodes.length} online · Relay v{normalizeVer(state.relay_version)} (proto
            v{state.min_protocol_version ?? 3}..v{state.protocol_version ?? 4}) · Update Source:{' '}
            {defaultUpdateSource}
          </span>
        </div>
        <div className="row">
          <button
            className={tab === 'nodes' ? 'btn primary' : 'btn'}
            onClick={() => setTab('nodes')}
          >
            Nodes ({nodes.length})
          </button>
          <button
            className={tab === 'install' ? 'btn primary' : 'btn'}
            onClick={() => setTab('install')}
          >
            Install &amp; Upgrade ({tokens.filter((t) => tokenStatus(t).text === 'Active').length})
          </button>
          <button
            className={tab === 'passkeys' ? 'btn primary' : 'btn'}
            onClick={() => setTab('passkeys')}
          >
            Passkeys ({passkeys.length})
          </button>
          <button className="btn" disabled={busy} onClick={() => void handleLogout()}>
            Sign Out
          </button>
        </div>
      </header>

      {error && <div className="alert">{error}</div>}

      {tab === 'nodes' && (
        <NodesTab
          nodes={nodes}
          pending={pending}
          upgradeCommand={upgradeCommand}
          copiedKey={copiedKey}
          busy={busy}
          onCopy={copyText}
          onOpenInstall={() => setTab('install')}
          onDecide={handleDecide}
          onEditNode={openEdit}
          onRequestRevokeNode={(node) =>
            setConfirmDialog({
              title: `Revoke "${node.display_name}"?`,
              message: `Node ${node.node_id} will be disconnected immediately and must re-enroll to reconnect.`,
              confirmLabel: 'Revoke Node',
              danger: true,
              onConfirm: async () => {
                setConfirmDialog(null);
                await runAction(async () => {
                  await api.revokeNode(node.node_id);
                  await refreshState();
                });
              },
            })
          }
        />
      )}

      {tab === 'install' && (
        <InstallTab
          defaultUpdateSource={defaultUpdateSource}
          upgradeCommand={upgradeCommand}
          tokens={tokens}
          issuedToken={issuedToken}
          copiedKey={copiedKey}
          busy={busy}
          onCopy={copyText}
          onIssueToken={async (payload) => {
            await runAction(async () => {
              const created = await api.createJoinToken(payload);
              setIssuedToken(created);
              await refreshState();
            });
          }}
          onRequestRevokeToken={(token) =>
            setConfirmDialog({
              title: 'Revoke Join Token?',
              message: `Token ${token.token_id} will immediately stop accepting new host enrollments.`,
              confirmLabel: 'Revoke Token',
              danger: true,
              onConfirm: async () => {
                setConfirmDialog(null);
                await runAction(async () => {
                  await api.revokeJoinToken(token.token_id);
                  await refreshState();
                });
              },
            })
          }
        />
      )}

      {tab === 'passkeys' && (
        <PasskeysTab
          passkeys={passkeys}
          busy={busy}
          onRequestAddPasskey={() =>
            setConfirmDialog({
              title: 'Add Backup Passkey',
              message: 'Register another hardware key or device Passkey for this relay.',
              confirmLabel: 'Register Passkey',
              inputLabel: 'Passkey Name',
              inputPlaceholder: 'e.g. iPhone Face ID, YubiKey',
              initialInput: 'Backup Passkey',
              onConfirm: async (label) => {
                setConfirmDialog(null);
                if (!label) return;
                await runAction(async () => {
                  await api.registerPasskey(label);
                  await refreshState();
                });
              },
            })
          }
          onRequestDeletePasskey={(pk) =>
            setConfirmDialog({
              title: `Delete Passkey "${pk.label}"?`,
              message:
                'Any active admin sessions created with this Passkey will be revoked immediately.',
              confirmLabel: 'Delete Passkey',
              danger: true,
              onConfirm: async () => {
                setConfirmDialog(null);
                await runAction(async () => {
                  await api.deletePasskey(pk.credential_id);
                  await refreshState();
                });
              },
            })
          }
        />
      )}

      {editing && (
        <div className="modal-backdrop" onClick={() => !busy && setEditing(null)}>
          <form className="card modal" onClick={(e) => e.stopPropagation()} onSubmit={saveEdit}>
            <h2>Configure {editing.display_name}</h2>
            <label>
              Display Name
              <input
                value={editName}
                onChange={(e) => setEditName(e.target.value)}
                required
              />
            </label>
            <label>
              Public Direct Endpoints (one per line, e.g. 203.0.113.10:7740)
              <textarea
                rows={3}
                value={editPublic}
                onChange={(e) => setEditPublic(e.target.value)}
              />
            </label>
            <label>
              Labels (one key=value per line)
              <textarea
                rows={4}
                value={editLabelsText}
                onChange={(e) => setEditLabelsText(e.target.value)}
              />
            </label>
            <div className="row" style={{ justifyContent: 'flex-end' }}>
              <button
                className="btn"
                type="button"
                disabled={busy}
                onClick={() => setEditing(null)}
              >
                Cancel
              </button>
              <button className="btn primary" type="submit" disabled={busy}>
                {busy ? 'Saving…' : 'Save Changes'}
              </button>
            </div>
          </form>
        </div>
      )}

      <ConfirmModal
        dialog={confirmDialog}
        busy={busy}
        onClose={() => setConfirmDialog(null)}
      />
    </div>
  );
}
