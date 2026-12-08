import { useEffect, useRef, useState } from 'react';
import {
  ARCHI_DOC_EXTENSIONS,
  ARCHI_DOC_TYPES,
  DEFAULT_ARCHI_DOC_TYPE,
  archiDocService,
  extractArchiDocError,
  isAcceptedArchiDocFile,
  type AIBuildResponse,
  type ArchiDocExportFormat,
  type ArchiDocType,
} from '../services/archiDocService';
import { oracleService, type AIProviderId, type AvailableProvider } from '../services/oracleService';
import { MarkdownRenderer } from '../components/MarkdownRenderer';
import { useTranslation } from '../hooks/useLanguage';

/**
 * Build Architecture Document page.
 *
 * The user selects the type of architecture document (OPCP Core, OPCP Core +
 * CloudStore, OPCP Core + CloudStore + VCF), which selects the Word template
 * of the `./templates` folder, and picks a file from the local disk; the
 * selected agentic AI updates the template with the values of that file.
 * The result is previewed and exported as Word or PDF.
 */

const INSTRUCTIONS_MAX_LENGTH = 5000;

export const BuildArchiDocPage = () => {
  const { t } = useTranslation();

  const [docType, setDocType] = useState<ArchiDocType>(DEFAULT_ARCHI_DOC_TYPE);
  const [file, setFile] = useState<File | null>(null);
  const [fileError, setFileError] = useState<string | null>(null);
  const fileInputRef = useRef<HTMLInputElement | null>(null);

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

  const handleDocTypeChange = (next: ArchiDocType) => {
    if (next === docType) return;
    setDocType(next);
    // A result belongs to the template it was generated from.
    setError(null);
    setResult(null);
    setDownloadError(null);
  };

  const handleFileChange = (e: React.ChangeEvent<HTMLInputElement>) => {
    const selected = e.target.files?.[0] ?? null;
    setError(null);
    setResult(null);
    setDownloadError(null);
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

  const noProvider = !loadingProviders && providers.length === 0;
  const generateDisabled = running || !file || !providerId || noProvider;

  const handleGenerate = async () => {
    if (!file) {
      setFileError(t('page.buildArchiDoc.file.required'));
      return;
    }
    if (!providerId) return;
    setError(null);
    setResult(null);
    setDownloadError(null);
    setRunning(true);
    try {
      setResult(await archiDocService.buildWithAI(file, providerId, docType, instructions));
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
      await archiDocService.exportAIResult(result.content, result.source_name, format, result.doc_type);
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

  return (
    <div className="max-w-4xl mx-auto">
      <h1 className="text-2xl font-bold text-[#000E9C] mb-2">{t('page.buildArchiDoc.title')}</h1>
      <p className="text-sm text-gray-600 mb-5">{t('page.buildArchiDoc.intro')}</p>

      {/* ---- Section 1: generation method (agentic AI) + type of document ---- */}
      <section className="card p-6 mb-5">
        <h2 className="text-lg font-semibold text-[#000E9C] mb-3">{t('page.buildArchiDoc.section.mode')}</h2>
        <p className="text-sm text-gray-700 mb-4">
          <span className="font-medium">{t('page.buildArchiDoc.mode.ai')}</span>
          <span className="block text-gray-500">{t('page.buildArchiDoc.mode.ai.help')}</span>
        </p>
        <fieldset>
          <legend className="text-sm font-medium text-gray-700 mb-2">{t('page.buildArchiDoc.docType.label')}</legend>
          <div className="grid gap-3 sm:grid-cols-3">
            {ARCHI_DOC_TYPES.map((option) => {
              const selected = option.id === docType;
              return (
                <label
                  key={option.id}
                  className={`flex items-start gap-2 p-3 border rounded cursor-pointer transition-colors ${
                    selected ? 'border-[#000E9C] bg-[#000E9C]/5' : 'border-gray-300 hover:border-[#4949FF]'
                  } ${running ? 'opacity-60 cursor-not-allowed' : ''}`}
                >
                  <input
                    type="radio"
                    name="archi-doc-type"
                    value={option.id}
                    checked={selected}
                    disabled={running}
                    onChange={() => handleDocTypeChange(option.id)}
                    className="mt-1 accent-[#000E9C]"
                  />
                  <span className="text-sm">
                    <span className="block font-medium text-gray-800">{t(`page.buildArchiDoc.docType.${option.id}`)}</span>
                    <span className="block text-gray-500">{t(`page.buildArchiDoc.docType.${option.id}.help`)}</span>
                    <span className="block mt-1 text-xs text-gray-400 break-all">templates/{option.template}</span>
                  </span>
                </label>
              );
            })}
          </div>
        </fieldset>
      </section>

      {/* ---- Section 2: input file ---- */}
      <section className="card p-6 mb-5">
        <h2 className="text-lg font-semibold text-[#000E9C] mb-3">{t('page.buildArchiDoc.section.file')}</h2>
        <p className="text-sm text-gray-600 mb-3">{t('page.buildArchiDoc.file.help.ai')}</p>
        <input
          ref={fileInputRef}
          type="file"
          accept={ARCHI_DOC_EXTENSIONS.join(',')}
          onChange={handleFileChange}
          aria-label={t('page.buildArchiDoc.section.file')}
          className="text-sm text-gray-700"
        />
        {file && (
          <p className="mt-2 text-sm text-gray-600">
            {file.name} ({Math.max(1, Math.round(file.size / 1024))} KB)
          </p>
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
