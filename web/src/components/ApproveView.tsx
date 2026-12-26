import React, { useEffect, useState } from 'react';
import type { PendingEnrollment } from '../api';

interface ApproveViewProps {
  enrollment: PendingEnrollment | null;
  approveDone: string | null;
  error: string | null;
  busy: boolean;
  onDecide: (id: string, approve: boolean, customName?: string, group?: string) => Promise<void>;
  onOpenDashboard: () => void;
}

export function ApproveView({
  enrollment,
  approveDone,
  error,
  busy,
  onDecide,
  onOpenDashboard,
}: ApproveViewProps) {
  const [approveName, setApproveName] = useState(enrollment?.display_name ?? '');
  const [approveGroup, setApproveGroup] = useState('');

  useEffect(() => {
    if (enrollment) setApproveName(enrollment.display_name);
  }, [enrollment?.enrollment_id]);

  return (
    <div className="shell center">
      <div className="card auth-card">
        <h1>Approve Device</h1>
        {error && <div className="alert">{error}</div>}
        {approveDone ? (
          <>
            <div className="success">{approveDone}</div>
            <button className="btn primary" onClick={onOpenDashboard}>
              Open Node Dashboard
            </button>
          </>
        ) : enrollment ? (
          <>
            <div className="code-box">{enrollment.verification_code}</div>
            <dl className="meta">
              <dt>Node ID</dt>
              <dd>
                <code>{enrollment.node_id}</code>
              </dd>
              <dt>Platform</dt>
              <dd>{enrollment.platform}</dd>
              <dt>Capabilities</dt>
              <dd>
                {enrollment.capabilities.host && <span className="pill">Host</span>}
                {enrollment.capabilities.client && <span className="pill">Client</span>}
              </dd>
              <dt>Key Fingerprint</dt>
              <dd>
                <code>{enrollment.dual_fingerprint || enrollment.fingerprint}</code>
              </dd>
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
                onClick={() =>
                  void onDecide(enrollment.enrollment_id, true, approveName, approveGroup)
                }
              >
                Approve Node
              </button>
              <button
                className="btn danger"
                disabled={busy || enrollment.status !== 'pending'}
                onClick={() => void onDecide(enrollment.enrollment_id, false)}
              >
                Reject
              </button>
            </div>
          </>
        ) : (
          <button className="btn" onClick={onOpenDashboard}>
            Back to Dashboard
          </button>
        )}
      </div>
    </div>
  );
}
