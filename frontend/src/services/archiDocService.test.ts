import { beforeEach, describe, expect, it, vi } from 'vitest';

const post = vi.fn();
const get = vi.fn();
vi.mock('./api', () => ({
  default: {
    post: (...args: unknown[]) => post(...args),
    get: (...args: unknown[]) => get(...args),
  },
}));

import { ARCHI_DOC_TYPES, archiDocService, selectFolderFiles } from './archiDocService';

/** A File carrying the webkitRelativePath a directory picker sets. */
function folderFile(path: string, body = 'x', size?: number): File {
  const file = new File([body], path.split('/').pop() as string);
  Object.defineProperty(file, 'webkitRelativePath', { value: path });
  if (size !== undefined) Object.defineProperty(file, 'size', { value: size });
  return file;
}

describe('archiDocService', () => {
  beforeEach(() => {
    post.mockReset();
    get.mockReset();
  });

  it('offers the three architecture document types, each with its Word template', () => {
    expect(ARCHI_DOC_TYPES.map((d) => d.id)).toEqual(['core', 'core_cloudstore', 'core_cloudstore_vcf']);
    for (const d of ARCHI_DOC_TYPES) expect(d.template).toMatch(/^Document-architecture-OPCP-Core.*-template\.docx$/);
  });

  it('lists the templates of the ./templates folder', async () => {
    const templates = [{ name: 'A-template.docx', doc_type: null, size: 10 }];
    get.mockResolvedValue({ data: { templates } });
    expect(await archiDocService.listTemplates()).toEqual(templates);
    expect(get).toHaveBeenCalledWith('/archi-doc/templates');
  });

  it('sends a single file / archive with the selected template', async () => {
    post.mockResolvedValue({ data: { content: 'x' } });
    const file = new File(['{}'], 'result.tar.gz');
    await archiDocService.buildWithAI({ kind: 'file', file }, 'openai', 'T-template.docx', '  notes  ');
    const [url, form] = post.mock.calls[0] as [string, FormData];
    expect(url).toBe('/archi-doc/ai');
    expect(form.get('file')).toBeInstanceOf(File);
    expect(form.getAll('files')).toEqual([]);
    expect(form.get('template')).toBe('T-template.docx');
    expect(form.get('ai_provider')).toBe('openai');
    expect(form.get('instructions')).toBe('notes');
  });

  it('sends the files of a folder with their relative paths', async () => {
    post.mockResolvedValue({ data: { content: 'x' } });
    const folder = selectFolderFiles([folderFile('data/params.json'), folderFile('data/sub/notes.txt')]);
    await archiDocService.buildWithAI({ kind: 'folder', folder }, 'claude', 'T.docx');
    const form = post.mock.calls[0][1] as FormData;
    expect(form.get('file')).toBeNull();
    expect(form.getAll('files')).toHaveLength(2);
    expect(form.getAll('paths')).toEqual(['data/params.json', 'data/sub/notes.txt']);
  });

  it('keeps only the readable, visible, small files of a folder', () => {
    const folder = selectFolderFiles([
      folderFile('data/params.json'),
      folderFile('data/.git/config.txt'),
      folderFile('data/.hidden.json'),
      folderFile('data/image.png'),
      folderFile('data/huge.log', 'x', 3 * 1024 * 1024),
      folderFile('data/empty.txt', ''),
      folderFile('data/report.pdf'),
    ]);
    expect(folder.name).toBe('data');
    expect(folder.files.map((f) => f.path)).toEqual(['data/params.json', 'data/report.pdf']);
    expect(folder.ignored).toBe(5);
  });

  it('sends the template name with the export request', async () => {
    post.mockResolvedValue({ data: new Blob(['x']), headers: {} });
    const createObjectURL = vi.fn(() => 'blob:x');
    const revokeObjectURL = vi.fn();
    Object.assign(window.URL, { createObjectURL, revokeObjectURL });
    await archiDocService.exportAIResult('# doc', 'data/', 'docx', 'Document-architecture-OPCP-Core-template.docx');
    expect(post.mock.calls[0][1]).toEqual({
      content: '# doc',
      source_name: 'data/',
      format: 'docx',
      template_name: 'Document-architecture-OPCP-Core-template.docx',
    });
  });
});
