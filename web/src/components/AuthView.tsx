import React, { useState } from 'react';
import type { AdminState } from '../api';

interface AuthViewProps {
  state: AdminState | null;
  approveId: string | null;
  error: string | null;
  busy: boolean;
  onRetryConnect: () => void;
  onBootstrap: (label: string, bootstrapToken: string) => Promise<void>;
  onLogin: () => Promise<void>;
}

export function AuthView({
  state,
  approveId,
  error,
  busy,
  onRetryConnect,
  onBootstrap,
  onLogin,
}: AuthViewProps) {
  const [bootstrapToken, setBootstrapToken] = useState('');
  const [keyLabel, setKeyLabel] = useState('Primary Passkey');

  if (!state) {
    return (
      <div className="shell center">
        <div className="card auth-card">
          <h1>NyaTerminal Relay</h1>
          {error ? (
            <>
              <div className="alert">{error}</div>
              <button className="btn primary" onClick={onRetryConnect} disabled={busy}>
                {busy ? 'Retrying…' : 'Retry Connection'}
              </button>
            </>
          ) : (
            <p className="muted" style={{ margin: 0 }}>
              Connecting to NyaTerminal Relay…
            </p>
          )}
        </div>
      </div>
    );
  }

  if (!state.initialized) {
    return (
      <div className="shell center">
        <form
          className="card auth-card"
          onSubmit={(e) => {
            e.preventDefault();
            void onBootstrap(keyLabel.trim() || 'Owner Passkey', bootstrapToken.trim());
          }}
        >
          <h1>NyaTerminal Relay</h1>
          <p className="muted">
            First-time setup. Enter the bootstrap token printed in <code>nyaterminal-relay</code>{' '}
            logs to bind your owner Passkey.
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
        <button className="btn primary" onClick={() => void onLogin()} disabled={busy}>
          {busy ? 'Waiting for Passkey…' : 'Sign in with Passkey'}
        </button>
      </div>
    </div>
  );
}
