/**
 * Enterprise Offline Mutation Queue
 * Manages background execution, exponential backoff, conflict resolution, and offline telemetry.
 */
import { useState, useEffect } from 'react';
import { syncStore, type PendingMutation } from '../lib/sync-store';
import { logger } from '../utils/logger';

export type MutationProcessor<TVariables = any, TResult = any> = (
  variables: TVariables
) => Promise<TResult>;

type SyncListener = (pendingCount: number, isSyncing: boolean) => void;

function isFatalClientError(err: any): boolean {
  if (!err) return false;
  const status = err.status || err.statusCode;
  if (status === 400 || status === 422 || status === 403 || status === 401) {
    return true;
  }
  const code = String(err.code || '');
  if (code.startsWith('23') || code.startsWith('PGRST1') || code.startsWith('PGRST2')) {
    return true;
  }
  return false;
}

class OfflineMutationQueueManager {
  private readonly handlers = new Map<string, MutationProcessor>();
  private isProcessing = false;
  private readonly listeners = new Set<SyncListener>();
  private readonly maxRetries = 5;

  /**
   * Register an action handler by mutation key prefix or exact name
   */
  public registerHandler(key: string, processor: MutationProcessor) {
    this.handlers.set(key, processor);
  }

  /**
   * Subscribe to queue status changes (pending count, syncing state)
   */
  public subscribe(listener: SyncListener): () => void {
    this.listeners.add(listener);
    void this.notifyListeners();
    return () => {
      this.listeners.delete(listener);
    };
  }

  private async notifyListeners() {
    const pending = await syncStore.getPending();
    const count = pending.length;
    this.listeners.forEach(fn => {
      fn(count, this.isProcessing);
    });
  }

  /**
   * Add a mutation to the persistent queue and attempt immediate execution if online
   */
  public async addMutation(
    mutationKey: string[],
    variables: unknown,
    metadata?: PendingMutation['metadata'],
    options: { autoFlush?: boolean } = { autoFlush: true }
  ): Promise<string> {
    const id = await syncStore.enqueue({
      mutationKey,
      variables,
      ...(metadata ? { metadata } : {}),
    });

    await this.notifyListeners();

    // If online and autoFlush requested, trigger background processing
    if (options.autoFlush !== false && (typeof navigator === 'undefined' || navigator.onLine)) {
      void this.processQueue();
    }

    return id;
  }

  /**
   * Process all pending mutations sequentially in order of insertion
   */
  private async runLockedQueue(): Promise<{ processed: number; failed: number }> {
    if (this.isProcessing) return { processed: 0, failed: 0 };

    this.isProcessing = true;
    await this.notifyListeners();

    let processedCount = 0;
    let failedCount = 0;

    try {
      const pending = await syncStore.getPending();
      const sorted = [...pending].sort((a, b) => a.timestamp - b.timestamp);

      for (const item of sorted) {
        const primaryKey = Array.isArray(item.mutationKey)
          ? String(item.mutationKey[0])
          : String(item.mutationKey);
        const handler = this.handlers.get(primaryKey);

        if (!handler) {
          logger.warn(
            'OfflineSync',
            `No handler registered for mutation key: ${primaryKey}. Retrying later.`
          );
          continue;
        }

        try {
          await handler(item.variables);
          await syncStore.dequeue(item.id);
          processedCount++;
          logger.info('OfflineSync', `Successfully replayed mutation: ${item.id} (${primaryKey})`);
        } catch (err: unknown) {
          failedCount++;
          await syncStore.incrementRetry(item.id);
          logger.error('OfflineSync', `Failed to execute mutation ${item.id}:`, err);

          const isFatal = isFatalClientError(err);
          if (isFatal || item.retryCount >= this.maxRetries) {
            const errMsg = err instanceof Error ? err.message : 'rejected';
            const reason = isFatal
              ? `Fatal client error: ${errMsg}`
              : `Exceeded max retries (${String(this.maxRetries)})`;
            await syncStore.moveToDeadLetter(item, reason);
          } else {
            await new Promise(res =>
              setTimeout(res, Math.min(1000 * Math.pow(2, item.retryCount), 10000))
            );
          }
        }
      }
    } finally {
      this.isProcessing = false;
      await this.notifyListeners();
    }

    return { processed: processedCount, failed: failedCount };
  }

  public async processQueue(): Promise<{ processed: number; failed: number }> {
    if (this.isProcessing) {
      return { processed: 0, failed: 0 };
    }

    if (typeof navigator !== 'undefined' && !navigator.onLine) {
      return { processed: 0, failed: 0 };
    }

    const locksApi =
      typeof navigator !== 'undefined'
        ? (navigator as Navigator & { locks?: LockManager }).locks
        : undefined;
    if (locksApi !== undefined && typeof locksApi.request === 'function') {
      let lockedResult = { processed: 0, failed: 0 };
      await locksApi.request('alzhra-sync-queue-lock', { ifAvailable: true }, async lock => {
        if (lock === null) return;
        lockedResult = await this.runLockedQueue();
      });
      return lockedResult;
    }

    return await this.runLockedQueue();
  }

  /**
   * Get current count of pending offline items
   */
  public async getPendingCount(): Promise<number> {
    const pending = await syncStore.getPending();
    return pending.length;
  }
}

export const offlineMutationQueue = new OfflineMutationQueueManager();

/**
 * React hook to listen to offline sync queue state in UI components
 */
export function useOfflineQueueStatus() {
  const [status, setStatus] = useState<{ pendingCount: number; isSyncing: boolean }>({
    pendingCount: 0,
    isSyncing: false,
  });

  useEffect(() => {
    return offlineMutationQueue.subscribe((pendingCount, isSyncing) => {
      setStatus({ pendingCount, isSyncing });
    });
  }, []);

  return status;
}
