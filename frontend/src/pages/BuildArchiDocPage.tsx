import { useEffect, useRef, useState } from 'react';
import {
  ARCHI_DOC_EXTENSIONS,
  ARCHI_DOC_MAX_FOLDER_FILES,
  ARCHI_DOC_MAX_UPLOAD_BYTES,
  DEFAULT_ARCHI_DOC_TYPE,
  archiDocService,
  extractArchiDocError,
  isAcceptedArchiDocFile,
  selectFolderFiles,
  type AIBuildResponse,
  type ArchiDocExportFormat,
  type ArchiDocFolder,
  type ArchiDocSource,
  type ArchiDocTemplate,
} from '../services/archiDocService';
import { oracleService, type AIProviderId, type AvailableProvider } from '../services/oracleService';
import { MarkdownRenderer } from '../components/MarkdownRenderer';
import { useTranslation } from '../hooks/useLanguage';

/**
 * Build Architecture Document page.
 *
 * The user selects a Word template among the files of the backend
 * `./templates` folder, then the source of the deployment values: a folder
 * of the local disk (all its readable files are sent) or a `.tar.gz` archive
 * (or a single file). The selected agentic AI updates the template with
 * those values. The result is previewed and exported as Word or PDF.
 */

const INSTRUCTIONS_MAX_LENGTH = 5000;

type SourceKind = 'folder' | 'archive';

// Non-standard attributes of the directory picker (Chrome, Edge, Firefox, Safari).
const DIRECTORY_PICKER_ATTRS = { webkitdirectory: '', directory: '' } as Record<string, string>;

const formatSize = (bytes: number) =>
  bytes >= 1024 * 1024 ? `${(bytes / (1024 * 1024)).toFixed(1)} MB` : `${Math.max(1, Math.round(bytes / 1024))} KB`;

export const BuildArchiDocPage = () => {
  const { t } = useTranslation();

  const [templates, setTemplates] = useState<ArchiDocTemplate[]>([]);
  const [loadingTemplates, setLoadingTemplates] = useState(true);
  const [templatesError, setTemplatesError] = useState(false);
  const [templateName, setTemplateName] = useState('');

  const [sourceKind, setSourceKind] = useState<SourceKind>('folder');
  const [file, setFile] = useState<File | null>(null);
  const [folder, setFolder] = useState<ArchiDocFolder | null>(null);
  const [fileError, setFileError] = useState<string | null>(null);
  const fileInputRef = useRef<HTMLInputElement | null>(null);
  const folderInputRef = useRef<HTMLInputElement | null>(null);

  const [providers, setProviders] = useState<AvailableProvider[]>([]);
  const [loadingProviders, setLoadingProviders] = useState(true);
  const [providerId, setProviderId] = useState<AIProviderId | ''>('');
  const [instructions, setInstructions] = useState('');

  const [running, setRunning] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [result, setResult] = useState<AIBuildResponse | null>(null);
  const [downloading, setDownloading] = useState<ArchiDocExportFormat | null>(null);
  const [downloadError, setDownloadError] = useState<string | null>(null);

  useEffect(() => {
    let cancelled = false;
    archiDocService
      .listTemplates()
      .then((list) => {
        if (cancelled) return;
        setTemplates(list);
        const preselected = list.find((tpl) => tpl.doc_type === DEFAULT_ARCHI_DOC_TYPE) ?? list[0];
        setTemplateName(preselected ? preselected.name : '');
      })
      .catch(() => {
        if (!cancelled) setTemplatesError(true);
      })
      .finally(() => {
        if (!cancelled) setLoadingTemplates(false);
      });
    oracleService
      .getAvailableProviders()
      .then((res) => {
        if (cancelled) return;
        const enabled = res.providers.filter((p) => p.enabled);
        setProviders(enabled);
        const preselected = enabled.find((p) => p.default) ?? enabled[0];
        setProviderId(preselected ? preselected.id : '');
      })
      .catch(() => {
        if (!cancelled) setProviders([]);
      })
      .finally(() => {
        if (!cancelled) setLoadingProviders(false);
      });
    return () => {
      cancelled = true;
    };
  }, []);

  /** A result belongs to the template and the source it was generated from. */
  const clearResult = () => {
    setError(null);
    setResult(null);
    setDownloadError(null);
  };

  const handleTemplateChange = (next: string) => {
    if (next === templateName) return;
    setTemplateName(next);
    clearResult();
  };

  const handleSourceKindChange = (next: SourceKind) => {
    if (next === sourceKind) return;
    setSourceKind(next);
    setFile(null);
    setFolder(null);
    setFileError(null);
    if (fileInputRef.current) fileInputRef.current.value = '';
    if (folderInputRef.current) folderInputRef.current.value = '';
    clearResult();
  };

  const handleFileChange = (e: React.ChangeEvent<HTMLInputElement>) => {
    const selected = e.target.files?.[0] ?? null;
    clearResult();
    if (!selected) {
      setFile(null);
      return;
    }
    if (!isAcceptedArchiDocFile(selected.name)) {
      setFile(null);
      setFileError(`${t('page.buildArchiDoc.file.invalidType')} ${ARCHI_DOC_EXTENSIONS.join(', ')}`);
      if (fileInputRef.current) fileInputRef.current.value = '';
      return;
    }
    setFileError(null);
    setFile(selected);
  };

  const handleFolderChange = (e: React.ChangeEvent<HTMLInputElement>) => {
    const list = e.target.files;
    clearResult();
    if (!list || list.length === 0) {
      setFolder(null);
      return;
    }
    const selected = selectFolderFiles(list);
    let problem: string | null = null;
    if (selected.files.length === 0) problem = t('page.buildArchiDoc.folder.empty');
    else if (selected.files.length > ARCHI_DOC_MAX_FOLDER_FILES)
      problem = `${t('page.buildArchiDoc.folder.tooMany')} (${selected.files.length} > ${ARCHI_DOC_MAX_FOLDER_FILES})`;
    else if (selected.totalSize > ARCHI_DOC_MAX_UPLOAD_BYTES)
      problem = `${t('page.buildArchiDoc.folder.tooLarge')} (${formatSize(selected.totalSize)} > ${formatSize(ARCHI_DOC_MAX_UPLOAD_BYTES)})`;
    if (problem) {
      setFolder(null);
      setFileError(problem);
      if (folderInputRef.current) folderInputRef.current.value = '';
      return;
    }
    setFileError(null);
    setFolder(selected);
  };

  const source: ArchiDocSource | null =
    sourceKind === 'folder'
      ? folder && { kind: 'folder', folder }
      : file && { kind: 'file', file };

  const noProvider = !loadingProviders && providers.length === 0;
  const generateDisabled = running || !source || !templateName || !providerId || noProvider;

  const handleGenerate = async () => {
    if (!source) {
      setFileError(t('page.buildArchiDoc.file.required'));
      return;
    }
    if (!providerId || !templateName) return;
    clearResult();
    setRunning(true);
    try {
      setResult(await archiDocService.buildWithAI(source, providerId, templateName, instructions));
    } catch (err) {
      const message = await extractArchiDocError(err);
      setError(message ? `${t('page.buildArchiDoc.error.generate')} (${message})` : t('page.buildArchiDoc.error.generate'));
    } finally {
      setRunning(false);
    }
  };

  const handleDownload = async (format: ArchiDocExportFormat) => {
    if (!result) return;
    setDownloading(format);
    setDownloadError(null);
    try {
      await archiDocService.exportAIResult(result.content, result.source_name, format, result.template_name);
    } catch {
      setDownloadError(t('page.buildArchiDoc.error.download'));
    } finally {
      setDownloading(null);
    }
  };

  const handleCopy = async () => {
    if (!result) return;
    try {
      await navigator.clipboard.writeText(result.content);
    } catch {
      /* best effort */
    }
  };

  const primaryBtn =
    'px-4 py-2 text-sm font-medium text-white bg-[#000E9C] rounded hover:bg-[#4949FF] disabled:bg-gray-300 disabled:cursor-not-allowed transition-colors';
  const optionCard = (selected: boolean) =>
    `flex items-start gap-2 p-3 border rounded cursor-pointer transition-colors ${
      selected ? 'border-[#000E9C] bg-[#000E9C]/5' : 'border-gray-300 hover:border-[#4949FF]'
    } ${running ? 'opacity-60 cursor-not-allowed' : ''}`;

  return (
    <div className="max-w-4xl mx-auto">
      <h1 className="text-2xl font-bold text-[#000E9C] mb-2">{t('page.buildArchiDoc.title')}</h1>
      <p className="text-sm text-gray-600 mb-5">{t('page.buildArchiDoc.intro')}</p>

      {/* ---- Section 1: generation method (agentic AI) + template of ./templates ---- */}
      <section className="card p-6 mb-5">
        <h2 className="text-lg font-semibold text-[#000E9C] mb-3">{t('page.buildArchiDoc.section.mode')}</h2>
        <p className="text-sm text-gray-700 mb-4">
          <span className="font-medium">{t('page.buildArchiDoc.mode.ai')}</span>
          <span className="block text-gray-500">{t('page.buildArchiDoc.mode.ai.help')}</span>
        </p>
        <fieldset>
          <legend className="text-sm font-medium text-gray-700 mb-2">{t('page.buildArchiDoc.template.label')}</legend>
          {loadingTemplates ? (
            <p className="text-sm text-gray-600">{t('page.buildArchiDoc.template.loading')}</p>
          ) : templatesError ? (
            <div className="bg-red-50 border border-red-200 text-red-700 px-3 py-2 rounded text-sm">
              {t('page.buildArchiDoc.template.error')}
            </div>
          ) : templates.length === 0 ? (
            <div className="bg-yellow-50 border border-yellow-200 text-yellow-800 px-3 py-2 rounded text-sm">
              {t('page.buildArchiDoc.template.none')}
            </div>
          ) : (
            <div className="grid gap-3 sm:grid-cols-3">
              {templates.map((tpl) => {
                const selected = tpl.name === templateName;
                return (
                  <label key={tpl.name} className={optionCard(selected)}>
                    <input
                      type="radio"
                      name="archi-doc-template"
                      value={tpl.name}
                      checked={selected}
                      disabled={running}
                      onChange={() => handleTemplateChange(tpl.name)}
                      className="mt-1 accent-[#000E9C]"
                    />
                    <span className="text-sm">
                      {tpl.doc_type ? (
                        <>
                          <span className="block font-medium text-gray-800">{t(`page.buildArchiDoc.docType.${tpl.doc_type}`)}</span>
                          <span className="block text-gray-500">{t(`page.buildArchiDoc.docType.${tpl.doc_type}.help`)}</span>
                        </>
                      ) : (
                        <span className="block text-gray-500">{t('page.buildArchiDoc.template.custom.help')}</span>
                      )}
                      <span className="block mt-1 text-xs text-gray-400 break-all">templates/{tpl.name}</span>
                    </span>
                  </label>
                );
              })}
            </div>
          )}
        </fieldset>
      </section>

      {/* ---- Section 2: source (folder or .tar.gz archive) ---- */}
      <section className="card p-6 mb-5">
        <h2 className="text-lg font-semibold text-[#000E9C] mb-3">{t('page.buildArchiDoc.section.file')}</h2>
        <fieldset className="mb-4">
          <legend className="sr-only">{t('page.buildArchiDoc.section.file')}</legend>
          <div className="grid gap-3 sm:grid-cols-2">
            {(['folder', 'archive'] as const).map((kind) => (
              <label key={kind} className={optionCard(kind === sourceKind)}>
                <input
                  type="radio"
                  name="archi-doc-source"
                  value={kind}
                  checked={kind === sourceKind}
                  disabled={running}
                  onChange={() => handleSourceKindChange(kind)}
                  className="mt-1 accent-[#000E9C]"
                />
                <span className="text-sm font-medium text-gray-800">{t(`page.buildArchiDoc.source.${kind}`)}</span>
              </label>
            ))}
          </div>
        </fieldset>

        {sourceKind === 'folder' ? (
          <>
            <p className="text-sm text-gray-600 mb-3">{t('page.buildArchiDoc.file.help.folder')}</p>
            <input
              ref={folderInputRef}
              type="file"
              multiple
              {...DIRECTORY_PICKER_ATTRS}
              onChange={handleFolderChange}
              disabled={running}
              aria-label={t('page.buildArchiDoc.source.folder')}
              className="text-sm text-gray-700"
            />
            {folder && (
              <p className="mt-2 text-sm text-gray-600">
                {folder.name}/ — {folder.files.length} {t('page.buildArchiDoc.folder.kept')} ({formatSize(folder.totalSize)})
                {folder.ignored > 0 && `, ${folder.ignored} ${t('page.buildArchiDoc.folder.ignored')}`}
              </p>
            )}
          </>
        ) : (
          <>
            <p className="text-sm text-gray-600 mb-3">{t('page.buildArchiDoc.file.help.ai')}</p>
            <input
              ref={fileInputRef}
              type="file"
              accept={ARCHI_DOC_EXTENSIONS.join(',')}
              onChange={handleFileChange}
              disabled={running}
              aria-label={t('page.buildArchiDoc.source.archive')}
              className="text-sm text-gray-700"
            />
            {file && (
              <p className="mt-2 text-sm text-gray-600">
                {file.name} ({formatSize(file.size)})
              </p>
            )}
          </>
        )}
        {fileError && (
          <div className="mt-3 bg-red-50 border border-red-200 text-red-700 px-3 py-2 rounded text-sm">{fileError}</div>
        )}
      </section>

      {/* ---- Section 3: provider + instructions ---- */}
      <section className="card p-6 mb-5">
        <h2 className="text-lg font-semibold text-[#000E9C] mb-3">{t('page.buildArchiDoc.section.ai')}</h2>
        <label className="block mb-4">
          <span className="text-sm font-medium text-gray-700 mb-1 block">{t('page.documentAdapter.provider.label')}</span>
          {loadingProviders ? (
            <p className="text-sm text-gray-600">{t('page.documentAdapter.generating')}</p>
          ) : noProvider ? (
            <div className="bg-yellow-50 border border-yellow-200 text-yellow-800 px-3 py-2 rounded text-sm">
              {t('page.documentAdapter.provider.none')}
            </div>
          ) : (
            <select
              value={providerId}
              onChange={(e) => setProviderId(e.target.value as AIProviderId)}
              aria-label={t('page.documentAdapter.provider.label')}
              className="w-full px-3 py-2.5 border border-gray-300 rounded text-sm focus:ring-2 focus:ring-[#4949FF] focus:border-transparent"
            >
              {providers.map((p) => (
                <option key={p.id} value={p.id}>
                  {p.model ? `${p.name} — ${p.model}` : p.name}
                </option>
              ))}
            </select>
          )}
        </label>
        <label className="block">
          <span className="text-sm font-medium text-gray-700 mb-1 block">{t('page.buildArchiDoc.instructions.label')}</span>
          <textarea
            value={instructions}
            onChange={(e) => setInstructions(e.target.value)}
            maxLength={INSTRUCTIONS_MAX_LENGTH}
            rows={4}
            placeholder={t('page.buildArchiDoc.instructions.placeholder')}
            className="w-full px-3 py-2.5 border border-gray-300 rounded text-sm focus:ring-2 focus:ring-[#4949FF] focus:border-transparent resize-y"
          />
        </label>
        <p className="mt-1 text-xs text-gray-500 text-right">
          {instructions.length} / {INSTRUCTIONS_MAX_LENGTH}
        </p>
      </section>

      {/* ---- Section 4: generation & download ---- */}
      <section className="card p-6 mb-5">
        <h2 className="text-lg font-semibold text-[#000E9C] mb-3">{t('page.documentAdapter.section.generate')}</h2>
        <div className="flex items-center gap-3">
          <button type="button" onClick={() => void handleGenerate()} disabled={generateDisabled} className={primaryBtn}>
            {running ? t('page.documentAdapter.generating') : t('page.documentAdapter.generate')}
          </button>
          {running && (
            <span role="status" aria-live="polite" className="text-sm text-gray-600">
              {t('page.buildArchiDoc.running.ai')}
            </span>
          )}
        </div>

        {error && (
          <div className="mt-3 bg-red-50 border border-red-200 text-red-700 px-3 py-2 rounded text-sm">{error}</div>
        )}

        {result && (
          <div className="mt-5">
            <p className="text-xs text-gray-500 mb-2">
              {result.template_name} + {result.source_name} — {result.ai_provider}, {result.processing_time.toFixed(1)} s
            </p>
            <div className="border border-gray-200 rounded p-4 bg-white">
              <MarkdownRenderer content={result.content} />
            </div>
            <div className="flex flex-wrap items-center gap-3 mt-4">
              <button
                type="button"
                onClick={() => void handleCopy()}
                className="px-3 py-1.5 text-sm font-medium text-[#000E9C] border border-[#000E9C] rounded hover:bg-[#000E9C] hover:text-white transition-colors"
              >
                {t('page.documentAdapter.copy')}
              </button>
              {(['docx', 'pdf'] as const).map((fmt) => (
                <button
                  key={fmt}
                  type="button"
                  onClick={() => void handleDownload(fmt)}
                  disabled={downloading !== null}
                  className={primaryBtn}
                >
                  {downloading === fmt ? t('page.documentAdapter.generating') : t(`page.documentAdapter.download.${fmt}`)}
                </button>
              ))}
            </div>
          </div>
        )}

        {downloadError && (
          <div className="mt-3 bg-red-50 border border-red-200 text-red-700 px-3 py-2 rounded text-sm">{downloadError}</div>
        )}
      </section>
    </div>
  );
};
