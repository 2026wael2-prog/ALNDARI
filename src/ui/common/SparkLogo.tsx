import type React from 'react';
import { useCallback, useEffect, useRef, useState } from 'react';
import './SparkLogo.css';

interface SparkLogoProps {
  size?: number;
  className?: string;
}

// 10 particles fanned out from the spark point, in px relative to a 40px logo (scaled by size).
const PARTICLES = Array.from({ length: 10 }, (_, i) => {
  const a = (-100 + i * 26 + (i % 2 ? 8 : -6)) * (Math.PI / 180);
  const r = 22 + (i % 3) * 9;
  return { x: Math.cos(a) * r, y: Math.sin(a) * r, d: (i % 4) * 0.03 };
});

const Particles: React.FC<{ k: number }> = ({ k }) => (
  <>
    {PARTICLES.map((p, i) => (
      <span
        key={i}
        className="spark-logo__p"
        style={
          {
            '--x': `${String(p.x * k)}px`,
            '--y': `${String(p.y * k)}px`,
            '--d': `${String(p.d)}s`,
          } as React.CSSProperties
        }
      />
    ))}
  </>
);

/** App mark. Emits a burst of sparks from the star flare on hover / tap / keyboard. */
const SparkLogo: React.FC<SparkLogoProps> = ({ size = 40, className = '' }) => {
  const [burst, setBurst] = useState(0);
  const timer = useRef<number | undefined>(undefined);
  const k = size / 40;

  const fire = useCallback(() => {
    window.clearTimeout(timer.current);
    setBurst(0);
    window.requestAnimationFrame(() => {
      setBurst(1);
      timer.current = window.setTimeout(() => {
        setBurst(0);
      }, 900);
    });
  }, []);

  useEffect(
    () => () => {
      window.clearTimeout(timer.current);
    },
    [],
  );

  return (
    // eslint-disable-next-line jsx-a11y/no-noninteractive-element-interactions, jsx-a11y/click-events-have-key-events
    <span
      className={`spark-logo ${burst ? 'spark-logo--burst' : ''} ${className}`}
      style={{ width: size, height: size }}
      role="img"
      aria-label="Spark"
      onMouseEnter={fire}
      onClick={fire}
      onTouchStart={fire}
    >
      <img className="spark-logo__img" src="/icons/spark-mark-96.png" alt="" draggable={false} />
      <span className="spark-logo__glow spark-logo__glow--idle" />
      <span className="spark-logo__glow" />
      <Particles k={k} />
    </span>
  );
};

export default SparkLogo;
