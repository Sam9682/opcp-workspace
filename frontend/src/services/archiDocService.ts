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

/** Files read inside a source folder (mirrors BUNDLE_EXTENSIONS in the backend). */
export const ARCHI_DOC_FOLDER_EXTENSIONS: readonly string[] = [
  '.json', '.txt', '.md', '.yaml', '.yml', '.csv', '.log', '.pdf', '.docx', '.odt',
];

/** Accepted single-file extensions (mirrors AI_EXTENSIONS in the backend). */
export const ARCHI_DOC_EXTENSIONS: readonly string[] = ['.tar.gz', '.tgz', ...ARCHI_DOC_FOLDER_EXTENSIONS];

/** Limits mirroring the backend (MAX_BUNDLE_FILE_BYTES, MAX_UPLOAD_BYTES, MAX_FOLDER_FILES). */
export const ARCHI_DOC_MAX_FOLDER_FILE_BYTES = 2 * 1024 * 1024;
export const ARCHI_DOC_MAX_UPLOAD_BYTES = 20 * 1024 * 1024;
export const ARCHI_DOC_MAX_FOLDER_FILES = 500;

export function isAcceptedArchiDocFile(name: string): boolean {
  const lower = name.toLowerCase();
  return ARCHI_DOC_EXTENSIONS.some((ext) => lower.endsWith(ext));
}

/** A Word template of the backend `./templates` folder. */
export interface ArchiDocTemplate {
  name: string;
  /** Matching document type, or null for a template matching none. */
  doc_type: ArchiDocType | null;
  size: number;
}

/** The files of a source folder selected with a directory picker. */
export interface ArchiDocFolder {
  /** Name of the selected folder. */
  name: string;
  /** Files sent to the backend, with their path relative to the folder's parent. */
  files: { path: string; file: File }[];
  /** Number of files left out (hidden, unsupported type or too large). */
  ignored: number;
  totalSize: number;
}

export type ArchiDocSource = { kind: 'file'; file: File } | { kind: 'folder'; folder: ArchiDocFolder };

/**
 * Keep the files of a selected folder that the backend reads: supported type,
 * not hidden (no path segment starting with '.'), at most 2 MB.
 */
export function selectFolderFiles(fileList: ArrayLike<File>): ArchiDocFolder {
  const all = Array.from(fileList);
  const files: ArchiDocFolder['files'] = [];
  for (const file of all) {
    const path = (file as File & { webkitRelativePath?: string }).webkitRelativePath || file.name;
    const hidden = path.split('/').some((seg) => seg.startsWith('.'));
    const lower = file.name.toLowerCase();
    const supported = ARCHI_DOC_FOLDER_EXTENSIONS.some((ext) => lower.endsWith(ext));
    if (!hidden && supported && file.size > 0 && file.size <= ARCHI_DOC_MAX_FOLDER_FILE_BYTES) {
      files.push({ path, file });
    }
  }
  const firstPath = all.length
    ? (all[0] as File & { webkitRelativePath?: string }).webkitRelativePath || all[0].name
    : '';
  return {
    name: firstPath.split('/')[0] || 'folder',
    files,
    ignored: all.length - files.length,
    totalSize: files.reduce((sum, f) => sum + f.file.size, 0),
  };
}

export interface AIBuildResponse {
  content: string;
  source_name: string;
  template_name: string;
  ai_provider: string;
  processing_time: number;
  /** An ArchiDocType, or 'custom' for a template matching no known type. */
  doc_type: string;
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

/** File name stem of a template, without the extension and the "-template" suffix. */
function templateStem(templateName: string): string {
  return templateName.replace(/\.[^.]+$/, '').replace(/[-_ ]?template$/i, '') || 'Document-architecture';
}

export const archiDocService = {
  async listTemplates(): Promise<ArchiDocTemplate[]> {
    const response = await api.get<{ templates: ArchiDocTemplate[] }>('/archi-doc/templates');
    return response.data.templates ?? [];
  },

  async buildWithAI(
    source: ArchiDocSource,
    provider: AIProviderId,
    templateName: string,
    instructions?: string,
  ): Promise<AIBuildResponse> {
    const form = new FormData();
    if (source.kind === 'file') {
      form.append('file', source.file);
    } else {
      for (const { path, file } of source.folder.files) {
        form.append('files', file, path);
        form.append('paths', path);
      }
    }
    form.append('ai_provider', provider);
    form.append('template', templateName);
    if (instructions && instructions.trim()) form.append('instructions', instructions.trim());
    const response = await api.post<AIBuildResponse>('/archi-doc/ai', form);
    return response.data;
  },

  async exportAIResult(
    content: string,
    sourceName: string,
    format: ArchiDocExportFormat,
    templateName: string,
  ): Promise<void> {
    const response = await api.post(
      '/archi-doc/export',
      { content, source_name: sourceName, format, template_name: templateName },
      { responseType: 'blob' },
    );
    const disposition =
      (response.headers?.['content-disposition'] as string | undefined) ??
      (response.headers?.['Content-Disposition'] as string | undefined);
    saveBlob(response.data as Blob, filenameFromDisposition(disposition) ?? `${templateStem(templateName)}.${format}`);
  },
};
