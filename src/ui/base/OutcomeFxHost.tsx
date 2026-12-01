import type React from 'react';
import { useEffect, useRef, useState } from 'react';
import './OutcomeFxHost.css';
import { OUTCOME_FX_EVENT, type OutcomeFxDetail } from './outcomeFx';

const COLORS = ['#F5B301', '#22D3EE', '#10B981', '#6366F1', '#F43F5E', '#FFFFFF'];

const PIECES = Array.from({ length: 36 }, (_, i) => {
  const a = (-160 + (i / 35) * 140) * (Math.PI / 180);
  const dist = 160 + ((i * 53) % 190);
  return {
    c: COLORS[i % COLORS.length],
    x: Math.cos(a) * dist,
    y: Math.sin(a) * dist * 0.6 + 260 + ((i * 29) % 120),
    r: ((i * 97) % 720) - 360,
    d: (i % 9) * 0.04,
  };
});

const Confetti: React.FC = () => (
  <>
    {PIECES.map((p, i) => (
      <span
        key={i}
        className="ofx__piece"
        style={
          {
            '--c': p.c,
            '--x': `${String(p.x)}px`,
            '--y': `${String(p.y)}px`,
            '--r': `${String(p.r)}deg`,
            '--d': `${String(p.d)}s`,
          } as React.CSSProperties
        }
      />
    ))}
  </>
);

const HappyIcon: React.FC = () => (
  <svg className="ofx__svg" viewBox="0 0 80 80" fill="none" aria-hidden="true">
    <circle className="ofx__ring" cx="40" cy="40" r="30" stroke="#10B981" strokeWidth="6" strokeLinecap="round" />
    <path className="ofx__tick" d="M27 41l9 9 18-20" stroke="#10B981" strokeWidth="6" strokeLinecap="round" strokeLinejoin="round" />
  </svg>
);

const SadIcon: React.FC = () => (
  <svg className="ofx__svg" viewBox="0 0 80 80" fill="none" aria-hidden="true">
    <circle cx="40" cy="40" r="30" fill="#CBD5E1" stroke="#64748B" strokeWidth="4" />
    <g className="ofx__brow" stroke="#475569" strokeWidth="4" strokeLinecap="round">
      <path d="M25 29l10 3" />
      <path d="M55 29l-10 3" />
    </g>
    <circle cx="31" cy="39" r="3.5" fill="#334155" />
    <circle cx="49" cy="39" r="3.5" fill="#334155" />
    <path d="M30 56c6-6 14-6 20 0" stroke="#475569" strokeWidth="4" strokeLinecap="round" />
    <path className="ofx__tear" d="M52 43c-3 5-3 8 0 8s3-3 0-8z" fill="#38BDF8" />
  </svg>
);

/** Mounted once at the app root. Listens for playOutcomeFx() and shows a short overlay. */
const OutcomeFxHost: React.FC = () => {
  const [fx, setFx] = useState<(OutcomeFxDetail & { id: number }) | null>(null);
  const [leaving, setLeaving] = useState(false);
  const timers = useRef<number[]>([]);

  useEffect(() => {
    const onFx = (e: Event): void => {
      const detail = (e as CustomEvent<OutcomeFxDetail>).detail;
      timers.current.forEach(t => {
        window.clearTimeout(t);
      });
      setLeaving(false);
      setFx({ ...detail, id: Date.now() });
      const life = detail.kind === 'success' ? 2000 : 2200;
      timers.current = [
        window.setTimeout(() => {
          setLeaving(true);
        }, life),
        window.setTimeout(() => {
          setFx(null);
        }, life + 400),
      ];
    };
    window.addEventListener(OUTCOME_FX_EVENT, onFx);
    return () => {
      window.removeEventListener(OUTCOME_FX_EVENT, onFx);
    };
  }, []);

  if (!fx) return null;
  return (
    <div key={fx.id} className={`ofx ofx--${fx.kind} ${leaving ? 'ofx--out' : ''}`} role="status" aria-live="polite">
      {fx.kind === 'success' && <Confetti />}
      <div className="ofx__card">
        {fx.kind === 'success' ? <HappyIcon /> : <SadIcon />}
        <span className="ofx__label">{fx.label}</span>
      </div>
    </div>
  );
};

export default OutcomeFxHost;
