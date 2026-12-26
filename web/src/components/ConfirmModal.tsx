import React, { useEffect, useState } from 'react';

export interface ConfirmDialogState {
  title: string;
  message: string;
  confirmLabel: string;
  danger?: boolean;
  inputLabel?: string;
  inputPlaceholder?: string;
  initialInput?: string;
  onConfirm: (inputValue?: string) => Promise<void> | void;
}

interface ConfirmModalProps {
  dialog: ConfirmDialogState | null;
  busy: boolean;
  onClose: () => void;
}

export function ConfirmModal({ dialog, busy, onClose }: ConfirmModalProps) {
  const [value, setValue] = useState('');

  useEffect(() => {
    setValue(dialog?.initialInput ?? '');
  }, [dialog]);

  if (!dialog) return null;

  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault();
    if (dialog.inputLabel && !value.trim()) return;
    await dialog.onConfirm(dialog.inputLabel ? value.trim() : undefined);
  };

  return (
    <div className="modal-backdrop" onClick={() => !busy && onClose()}>
      <form className="card modal" onClick={(e) => e.stopPropagation()} onSubmit={handleSubmit}>
        <h2>{dialog.title}</h2>
        <p className="muted small" style={{ margin: 0 }}>
          {dialog.message}
        </p>
        {dialog.inputLabel && (
          <label>
            {dialog.inputLabel}
            <input
              autoFocus
              value={value}
              onChange={(e) => setValue(e.target.value)}
              placeholder={dialog.inputPlaceholder}
              required
            />
          </label>
        )}
        <div className="row" style={{ justifyContent: 'flex-end', marginTop: 4 }}>
          <button className="btn" type="button" disabled={busy} onClick={onClose}>
            Cancel
          </button>
          <button
            className={dialog.danger ? 'btn danger' : 'btn primary'}
            type="submit"
            disabled={busy || (Boolean(dialog.inputLabel) && !value.trim())}
          >
            {busy ? 'Working…' : dialog.confirmLabel}
          </button>
        </div>
      </form>
    </div>
  );
}
