import api from './api';
import type { AIProviderId } from './oracleService';

/**
 * Build Architecture Document service client (`/api/archi-doc/*`): the
 * agentic AI updates the CloudStore VCF parameters template (.odt) with the
 * values of the uploaded file, then the result is exported as PDF/Word.
 */

export type ArchiDocExportFormat = 'pdf' | 'docx';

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
  async buildWithAI(file: File, provider: AIProviderId, instructions?: string): Promise<AIBuildResponse> {
    const form = new FormData();
    form.append('file', file);
    form.append('ai_provider', provider);
    if (instructions && instructions.trim()) form.append('instructions', instructions.trim());
    const response = await api.post<AIBuildResponse>('/archi-doc/ai', form);
    return response.data;
  },

  async exportAIResult(content: string, sourceName: string, format: ArchiDocExportFormat): Promise<void> {
    const response = await api.post(
      '/archi-doc/export',
      { content, source_name: sourceName, format },
      { responseType: 'blob' },
    );
    const disposition =
      (response.headers?.['content-disposition'] as string | undefined) ??
      (response.headers?.['Content-Disposition'] as string | undefined);
    saveBlob(
      response.data as Blob,
      filenameFromDisposition(disposition) ?? `OPCP-CloudStore-VCF-parameters.${format}`,
    );
  },
};
