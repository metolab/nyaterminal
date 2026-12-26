import React from 'react';
import type { PasskeyRecord } from '../api';
import { formatTime } from '../utils';

interface PasskeysTabProps {
  passkeys: PasskeyRecord[];
  busy: boolean;
  onRequestAddPasskey: () => void;
  onRequestDeletePasskey: (pk: PasskeyRecord) => void;
}

export function PasskeysTab({
  passkeys,
  busy,
  onRequestAddPasskey,
  onRequestDeletePasskey,
}: PasskeysTabProps) {
  return (
    <section className="section">
      <div className="card-head" style={{ marginBottom: 12 }}>
        <h2 style={{ margin: 0 }}>Registered Passkeys</h2>
        <button className="btn primary" disabled={busy} onClick={onRequestAddPasskey}>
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
                onClick={() => onRequestDeletePasskey(pk)}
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
  );
}
