export type ExtractionQualityMode = 'fast' | 'high_accuracy';

export type ImportProgressStage =
  | 'idle'
  | 'preprocessing'
  | 'extracting'
  | 'verifying'
  | 'matching'
  | 'done';

export type ItemMatchStatus = 'matched' | 'suggested' | 'new';

export interface ProductMatchCandidate {
  id: string;
  name: string;
  sku: string;
  partNumber: string;
  brand: string;
  costPrice: number;
  sellingPrice: number;
  score: number;
  reason: 'exact_part_brand' | 'exact_part' | 'exact_sku' | 'exact_alt' | 'fuzzy_name';
}

export interface SupplierMatchCandidate {
  id: string;
  name: string;
  phone?: string;
  score: number;
}

export interface ExtractedInvoiceItem {
  id: string;
  name: string;
  brand: string;
  partNumber: string;
  size?: string;
  quantity: number;
  /** Alias used when mode === 'inventory' */
  stock_quantity?: number;
  unitPrice: number;
  /** Alias used when mode === 'inventory' */
  cost_price?: number;
  discount: number;
  lineTotal: number;
  confidence: number;
  warehouse_id?: string;
  /** Math check on this row */
  mathDiscrepancy?: number;
  mathWarning?: string;
  /** Catalog matching fields */
  matchStatus: ItemMatchStatus;
  matchedProductId?: string;
  matchedProductName?: string;
  matchedSku?: string;
  suggestedSellingPrice?: number;
  candidates?: ProductMatchCandidate[];
  [key: string]: unknown;
}

export interface InvoiceMathVerification {
  linesSum: number;
  expectedGrandTotal: number;
  documentGrandTotal: number | null;
  difference: number;
  isBalanced: boolean;
  discrepantRowCount: number;
  averageConfidence: number;
}

export interface ExtractedInvoiceResult {
  items: ExtractedInvoiceItem[];
  supplierName: string;
  supplierPhone?: string;
  invoiceNumber?: string;
  issueDate?: string;
  paymentMethod?: 'cash' | 'credit';
  currency: string;
  subtotal?: number;
  discount?: number;
  tax?: number;
  grandTotal?: number | null;
  notes?: string;
  modelUsed: string;
  processingMs: number;
  mathCheck: InvoiceMathVerification;
  warnings: string[];
}

export interface PreparedDocumentAsset {
  kind: 'image' | 'pdf' | 'spreadsheet';
  fileName: string;
  mimeType: string;
  /** Data URL for image/pdf (sent to vision model or rendered in preview) */
  dataUrl?: string;
  /** Structured CSV/TSV text extracted from Excel/CSV */
  textContent?: string;
  /** Original vs compressed size in bytes */
  originalBytes: number;
  preparedBytes: number;
}
