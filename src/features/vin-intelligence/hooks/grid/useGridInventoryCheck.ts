import { useEffect, useMemo, useRef, useState } from 'react';
import { vinService } from '../../services/vinService';
import type { ExcelGridPart, PartInventoryMatch } from '../../types';

export interface UseGridInventoryCheckReturn {
  matchesByRowId: Record<string, PartInventoryMatch>;
  isCheckingInventory: boolean;
  existingSelectedCount: number;
  newSelectedCount: number;
}

function buildRowsSignature(rows: ExcelGridPart[]): string {
  return rows
    .map(r => `${r._id}:${r.partNumber.trim().toUpperCase()}:${(r.description ?? r.baseName).trim()}`)
    .join('|');
}

function countSelectedMatches(
  rows: ExcelGridPart[],
  matchesByRowId: Record<string, PartInventoryMatch>
): { existingSelectedCount: number; newSelectedCount: number } {
  let existingSelectedCount = 0;
  let newSelectedCount = 0;
  for (const r of rows) {
    if (r.selected !== true) continue;
    if (Object.prototype.hasOwnProperty.call(matchesByRowId, r._id)) {
      existingSelectedCount += 1;
    } else {
      newSelectedCount += 1;
    }
  }
  return { existingSelectedCount, newSelectedCount };
}

export function useGridInventoryCheck(
  companyId: string | undefined,
  rows: ExcelGridPart[]
): UseGridInventoryCheckReturn {
  const [matchesByRowId, setMatchesByRowId] = useState<Record<string, PartInventoryMatch>>({});
  const [isCheckingInventory, setIsCheckingInventory] = useState(false);
  const requestSeqRef = useRef(0);
  const signature = useMemo(() => buildRowsSignature(rows), [rows]);

  useEffect(() => {
    if (companyId === undefined || companyId === '' || rows.length === 0) {
      setMatchesByRowId({});
      setIsCheckingInventory(false);
      return;
    }
    const seq = ++requestSeqRef.current;
    const timer = window.setTimeout(() => {
      setIsCheckingInventory(true);
      void vinService
        .matchPartsAgainstInventory(companyId, rows)
        .then(result => {
          if (requestSeqRef.current === seq) setMatchesByRowId(result);
        })
        .catch(() => {
          if (requestSeqRef.current === seq) setMatchesByRowId({});
        })
        .finally(() => {
          if (requestSeqRef.current === seq) setIsCheckingInventory(false);
        });
    }, 350);
    return () => {
      window.clearTimeout(timer);
    };
    // eslint-disable-next-line react-hooks/exhaustive-deps -- signature captures all relevant row fields
  }, [companyId, signature]);

  const counts = useMemo(
    () => countSelectedMatches(rows, matchesByRowId),
    [rows, matchesByRowId]
  );

  return { matchesByRowId, isCheckingInventory, ...counts };
}
