import { useEffect, useRef, useState } from 'react';
import { Check, TriangleAlert } from 'lucide-react';

type ConfirmOptions = { title: string; message?: string; confirmText: string; cancelText?: string; danger?: boolean };
type Toast = { id: number; text: string; tone: 'ok' | 'error' };

let openConfirm: ((options: ConfirmOptions, resolve: (value: boolean) => void) => void) | null = null;
let pushToast: ((toast: Toast) => void) | null = null;
let nextId = 1;

export const confirmAction = (options: ConfirmOptions) => new Promise<boolean>(resolve => {
  if (openConfirm) openConfirm(options, resolve); else resolve(false);
});
export const notify = (text: string, tone: Toast['tone'] = 'ok') => pushToast?.({ id: nextId++, text, tone });

export function FeedbackHost() {
  const [dialog, setDialog] = useState<{ options: ConfirmOptions; resolve: (value: boolean) => void } | null>(null);
  const [toasts, setToasts] = useState<Toast[]>([]);
  const cancelRef = useRef<HTMLButtonElement>(null);

  useEffect(() => {
    openConfirm = (options, resolve) => setDialog({ options, resolve });
    pushToast = toast => {
      setToasts(current => [...current.slice(-2), toast]);
      window.setTimeout(() => setToasts(current => current.filter(item => item.id !== toast.id)), toast.tone === 'error' ? 6000 : 3200);
    };
    return () => { openConfirm = null; pushToast = null; };
  }, []);

  const answer = (value: boolean) => { dialog?.resolve(value); setDialog(null); };
  useEffect(() => {
    if (!dialog) return;
    cancelRef.current?.focus();
    const onKey = (event: KeyboardEvent) => { if (event.key === 'Escape') answer(false); };
    window.addEventListener('keydown', onKey);
    return () => window.removeEventListener('keydown', onKey);
  }, [dialog]);

  return <>
    <div className="toast-stack" aria-live="polite">
      {toasts.map(toast => <div key={toast.id} className={`toast ${toast.tone}`} role={toast.tone === 'error' ? 'alert' : 'status'}>
        {toast.tone === 'ok' ? <Check size={18} /> : <TriangleAlert size={18} />}<span>{toast.text}</span>
      </div>)}
    </div>
    {dialog && <div className="dialog-backdrop" onClick={event => { if (event.target === event.currentTarget) answer(false); }}>
      <div className="dialog" role="alertdialog" aria-modal="true" aria-labelledby="dialog-title">
        <h2 id="dialog-title">{dialog.options.title}</h2>
        {dialog.options.message && <p>{dialog.options.message}</p>}
        <div className="dialog-actions">
          <button ref={cancelRef} className="ui-btn" onClick={() => answer(false)}>{dialog.options.cancelText || 'Volver'}</button>
          <button className={`ui-btn ${dialog.options.danger ? 'danger' : 'primary'}`} onClick={() => answer(true)}>{dialog.options.confirmText}</button>
        </div>
      </div>
    </div>}
  </>;
}
