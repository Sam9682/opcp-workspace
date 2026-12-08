import api from './api';
import type { AIProviderId } from './oracleService';

/**
 * Build Architecture Document service client (`/api/archi-doc/*`): the
 * agentic AI updates the Word architecture template of the selected document
 * type (read by the backend from `./templates`) with the values of the
 * uploaded file, then the result is exported as PDF/Word.
 */

export type ArchiDocExportFormat = 'pdf' | 'docx';

/** Type of architecture document (mirrors DOC_TYPES in the backend). */
export type ArchiDocType = 'core' | 'core_cloudstore' | 'core_cloudstore_vcf';

export interface ArchiDocTypeOption {
  id: ArchiDocType;
  /** Word template used by the backend, in the `./templates` folder. */
  template: string;
  /** File name stem of the exported document. */
  exportStem: string;
}

export const ARCHI_DOC_TYPES: readonly ArchiDocTypeOption[] = [
  {
    id: 'core',
    template: 'Document-architecture-OPCP-Core-template.docx',
    exportStem: 'Document-architecture-OPCP-Core',
  },
  {
    id: 'core_cloudstore',
    template: 'Document-architecture-OPCP-Core-CloudStore-template.docx',
    exportStem: 'Document-architecture-OPCP-Core-CloudStore',
  },
  {
    id: 'core_cloudstore_vcf',
    template: 'Document-architecture-OPCP-Core-CloudStore-VCF-template.docx',
    exportStem: 'Document-architecture-OPCP-Core-CloudStore-VCF',
  },
];

export const DEFAULT_ARCHI_DOC_TYPE: ArchiDocType = 'core_cloudstore_vcf';

/** Accepted file extensions (mirrors AI_EXTENSIONS in the backend). */
export const ARCHI_DOC_EXTENSIONS: readonly string[] = [
  '.json', '.tar.gz', '.tgz', '.txt', '.md', '.yaml', '.yml', '.csv', '.log', '.pdf', '.docx', '.odt',
];

export function isAcceptedArchiDocFile(name: string): boolean {
  const lower = name.toLowerCase();
  return ARCHI_DOC_EXTENSIONS.some((ext) => lower.endsWith(ext));
}

export interface AIBuildResponse {
  content: string;
  source_name: string;
  template_name: string;
  ai_provider: string;
  processing_time: number;
  doc_type: ArchiDocType;
}

function saveBlob(blob: Blob, filename: string): void {
  const url = window.URL.createObjectURL(blob);
  const anchor = window.document.createElement('a');
  anchor.href = url;
  anchor.download = filename;
  window.document.body.appendChild(anchor);
  anchor.click();
  anchor.remove();
  window.URL.revokeObjectURL(url);
}

function filenameFromDisposition(disposition: string | undefined): string | undefined {
  if (!disposition) return undefined;
  const ext = /filename\*=(?:UTF-8'')?([^;]+)/i.exec(disposition);
  if (ext) {
    try {
      return decodeURIComponent(ext[1].trim().replace(/^"|"$/g, ''));
    } catch {
      /* fall through */
    }
  }
  const plain = /filename="?([^";]+)"?/i.exec(disposition);
  return plain ? plain[1].trim() : undefined;
}

/** Extract the backend error message from an axios error (blob or JSON body). */
export async function extractArchiDocError(err: unknown): Promise<string | undefined> {
  const data = (err as { response?: { data?: unknown } })?.response?.data;
  let body: unknown = data;
  if (data instanceof Blob) {
    try {
      body = JSON.parse(await data.text());
    } catch {
      return undefined;
    }
  }
  const detail = (body as { detail?: { error?: { message?: string } } | string })?.detail;
  if (typeof detail === 'string') return detail;
  return detail?.error?.message;
}

export const archiDocService = {
  async buildWithAI(
    file: File,
    provider: AIProviderId,
    docType: ArchiDocType,
    instructions?: string,
  ): Promise<AIBuildResponse> {
    const form = new FormData();
    form.append('file', file);
    form.append('ai_provider', provider);
    form.append('doc_type', docType);
    if (instructions && instructions.trim()) form.append('instructions', instructions.trim());
    const response = await api.post<AIBuildResponse>('/archi-doc/ai', form);
    return response.data;
  },

  async exportAIResult(
    content: string,
    sourceName: string,
    format: ArchiDocExportFormat,
    docType: ArchiDocType = DEFAULT_ARCHI_DOC_TYPE,
  ): Promise<void> {
    const response = await api.post(
      '/archi-doc/export',
      { content, source_name: sourceName, format, doc_type: docType },
      { responseType: 'blob' },
    );
    const disposition =
      (response.headers?.['content-disposition'] as string | undefined) ??
      (response.headers?.['Content-Disposition'] as string | undefined);
    saveBlob(
      response.data as Blob,
      filenameFromDisposition(disposition) ??
        `${ARCHI_DOC_TYPES.find((d) => d.id === docType)?.exportStem ?? 'Document-architecture'}.${format}`,
    );
  },
};
