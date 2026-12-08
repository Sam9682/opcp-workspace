import { beforeEach, describe, expect, it, vi } from 'vitest';

const post = vi.fn();
vi.mock('./api', () => ({ default: { post: (...args: unknown[]) => post(...args) } }));

import { ARCHI_DOC_TYPES, archiDocService } from './archiDocService';

describe('archiDocService', () => {
  beforeEach(() => {
    post.mockReset();
  });

  it('offers the three architecture document types, each with its Word template', () => {
    expect(ARCHI_DOC_TYPES.map((d) => d.id)).toEqual(['core', 'core_cloudstore', 'core_cloudstore_vcf']);
    for (const d of ARCHI_DOC_TYPES) expect(d.template).toMatch(/^Document-architecture-OPCP-Core.*-template\.docx$/);
  });

  it('sends the selected document type with the AI build request', async () => {
    post.mockResolvedValue({ data: { content: 'x', doc_type: 'core' } });
    const file = new File(['{}'], 'params.json');
    await archiDocService.buildWithAI(file, 'openai', 'core', '  notes  ');
    const [url, form] = post.mock.calls[0] as [string, FormData];
    expect(url).toBe('/archi-doc/ai');
    expect(form.get('doc_type')).toBe('core');
    expect(form.get('ai_provider')).toBe('openai');
    expect(form.get('instructions')).toBe('notes');
  });

  it('sends the document type with the export request', async () => {
    post.mockResolvedValue({ data: new Blob(['x']), headers: {} });
    const createObjectURL = vi.fn(() => 'blob:x');
    const revokeObjectURL = vi.fn();
    Object.assign(window.URL, { createObjectURL, revokeObjectURL });
    await archiDocService.exportAIResult('# doc', 'params.json', 'docx', 'core_cloudstore');
    expect(post.mock.calls[0][1]).toEqual({
      content: '# doc',
      source_name: 'params.json',
      format: 'docx',
      doc_type: 'core_cloudstore',
    });
  });
});
