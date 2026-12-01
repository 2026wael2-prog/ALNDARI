import type React from 'react';
import { useEffect, useRef, useState } from 'react';
import './OutcomeFxHost.css';
import { OUTCOME_FX_EVENT, type OutcomeFxDetail } from './outcomeFx';

/** Total time the overlay stays on screen (4.6 s shown + 0.4 s fade out = 5 s). */
export const OUTCOME_FX_VISIBLE_MS = 5000;
const OUTCOME_FX_FADE_OUT_MS = 400;

const COLORS = ['#F5B301', '#22D3EE', '#10B981', '#6366F1', '#F43F5E', '#FFFFFF'];

const PIECES = Array.from({ length: 64 }, (_, i) => {
  const left = i % 2 === 0;
  const spread = ((i * 37) % 100) / 100;
  return {
    c: COLORS[i % COLORS.length],
    sx: left ? '4%' : '96%',
    x: (left ? 1 : -1) * (120 + spread * 520),
    y: -(280 + ((i * 53) % 360)),
    r: ((i * 97) % 900) - 450,
    d: (i % 16) * 0.07,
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
            '--sx': p.sx,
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

const STAR = 'M0-9l2.6 6.2 6.4.6-4.9 4.2 1.5 6.3L0 4.4l-5.6 3.4 1.5-6.3-4.9-4.2 6.4-.6z';
const STARS = [
  { x: 8, y: 14, d: '0s' },
  { x: 102, y: 20, d: '.2s' },
  { x: 14, y: 92, d: '.4s' },
  { x: 100, y: 88, d: '.1s' },
];

const HappyIcon: React.FC = () => (
  <svg className="ofx__svg" viewBox="0 0 110 110" fill="none" aria-hidden="true">
    {STARS.map(st => (
      <path key={st.d} className="ofx__star" d={STAR} fill="#F5B301" transform={`translate(${String(st.x)} ${String(st.y)})`} style={{ '--d': st.d } as React.CSSProperties} />
    ))}
    <g className="ofx__face">
      <circle cx="55" cy="55" r="36" fill="#FBBF24" stroke="#F59E0B" strokeWidth="4" />
      <ellipse className="ofx__eye" cx="43" cy="48" rx="4.5" ry="6" fill="#78350F" />
      <ellipse className="ofx__eye" cx="67" cy="48" rx="4.5" ry="6" fill="#78350F" />
      <circle cx="35" cy="62" r="5" fill="#FB7185" opacity=".55" />
      <circle cx="75" cy="62" r="5" fill="#FB7185" opacity=".55" />
      <path className="ofx__smile" d="M38 63c8 14 26 14 34 0" stroke="#78350F" strokeWidth="5" strokeLinecap="round" />
    </g>
  </svg>
);

const WarnTriangle: React.FC<{ side: 'l' | 'r' }> = ({ side }) => (
  <svg className={`ofx__warn ofx__warn--${side}`} viewBox="0 0 40 40" aria-hidden="true">
    <path d="M20 3L38 35H2z" fill="#F59E0B" stroke="#B45309" strokeWidth="2.5" strokeLinejoin="round" />
    <path d="M20 14v11" stroke="#7C2D12" strokeWidth="4" strokeLinecap="round" />
    <circle cx="20" cy="30" r="2.4" fill="#7C2D12" />
  </svg>
);

const SadIcon: React.FC = () => (
  <svg className="ofx__svg" viewBox="0 0 80 80" fill="none" aria-hidden="true">
    <circle cx="40" cy="40" r="30" fill="#CBD5E1" stroke="#64748B" strokeWidth="4" />
    <g stroke="#475569" strokeWidth="4" strokeLinecap="round">
      <path d="M25 29l10 3" />
      <path d="M55 29l-10 3" />
    </g>
    <circle cx="31" cy="39" r="3.5" fill="#334155" />
    <circle cx="49" cy="39" r="3.5" fill="#334155" />
    <path d="M30 56c6-6 14-6 20 0" stroke="#475569" strokeWidth="4" strokeLinecap="round" />
    <path className="ofx__tear" d="M52 43c-3 5-3 8 0 8s3-3 0-8z" fill="#38BDF8" />
  </svg>
);

const RAIN = Array.from({ length: 14 }, (_, i) => ({ l: `${String(4 + i * 7)}%`, d: `${String((i % 5) * 0.2)}s` }));

const Rain: React.FC = () => (
  <>
    {RAIN.map(r => (
      <span key={r.l} className="ofx__rain" style={{ '--l': r.l, '--d': r.d } as React.CSSProperties} />
    ))}
  </>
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
      const life = OUTCOME_FX_VISIBLE_MS - OUTCOME_FX_FADE_OUT_MS;
      timers.current = [
        window.setTimeout(() => {
          setLeaving(true);
        }, life),
        window.setTimeout(() => {
          setFx(null);
        }, OUTCOME_FX_VISIBLE_MS),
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
      {fx.kind === 'success' ? <Confetti /> : <Rain />}
      {fx.kind === 'success' && <div className="ofx__rays" />}
      <div className="ofx__card">
        {fx.kind === 'sad' && (
          <>
            <WarnTriangle side="l" />
            <WarnTriangle side="r" />
          </>
        )}
        {fx.kind === 'success' ? <HappyIcon /> : <SadIcon />}
        <span className="ofx__label">{fx.label}</span>
        {fx.sub !== undefined && <span className="ofx__sub">{fx.sub}</span>}
      </div>
    </div>
  );
};

export default OutcomeFxHost;
