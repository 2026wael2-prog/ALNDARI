import { journalEntrySchema, type JournalEntry } from '../../validators';
import { journalsApi } from '../../../features/accounting/api/journalsApi';

export class PostTransactionUsecase {
  static async execute(
    data: JournalEntry & { idempotencyKey?: string },
    companyId: string,
    userId: string,
    branchId?: string | null
  ): Promise<string> {
    // 1. التحقق من صحة البيانات (Client-Side Validation)
    const validatedData = journalEntrySchema.parse(data);
    const callerIdempotencyKey =
      typeof data.idempotencyKey === 'string' && data.idempotencyKey.trim().length > 0
        ? data.idempotencyKey.trim()
        : undefined;

    // 2. الترحيل عبر المحرك المركزي (Server-Side Execution)
    const journalId = await journalsApi.postJournalEntryRPC(companyId, userId, {
      date: validatedData.date,
      description: validatedData.description,
      lines: validatedData.lines.map(line => ({
        account_id: line.account_id,
        ...(line.party_id ? { party_id: line.party_id } : {}),
        debit: line.debit_amount,
        credit: line.credit_amount,
        description: line.description,
      })),
      reference_type: validatedData.reference_type ?? 'manual',
      currency_code: validatedData.currency_code ?? 'SAR',
      exchange_rate: validatedData.exchange_rate ?? 1,
      ...(branchId != null ? { branchId } : {}),
      ...(callerIdempotencyKey !== undefined ? { idempotencyKey: callerIdempotencyKey } : {}),
    } as Parameters<typeof journalsApi.postJournalEntryRPC>[2]);

    return journalId;
  }
}
