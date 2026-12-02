import { useEffect, useRef, useState } from 'react';
import {
  ARCHI_DOC_EXTENSIONS,
  archiDocService,
  extractArchiDocError,
  isAcceptedArchiDocFile,
  type AIBuildResponse,
  type ArchiDocExportFormat,
  type ArchiDocMode,
  type ScriptBuildResponse,
} from '../services/archiDocService';
import { oracleService, type AIProviderId, type AvailableProvider } from '../services/oracleService';
import { MarkdownRenderer } from '../components/MarkdownRenderer';
import { useTranslation } from '../hooks/useLanguage';

/**
 * Build Archi Doc page.
 *
 * The user picks a file from the local disk, then chooses how the document is
 * generated:
 *  - script: build-architecture-document.sh --render (parameters.json or a
 *    collected result .tar.gz) -> architecture .docx + script log;
 *  - ai: the selected AI provider updates the CloudStore VCF parameters
 *    template (.odt) with the values of the file -> preview + PDF/Word export.
 */

const INSTRUCTIONS_MAX_LENGTH = 5000;

/** Colour the [ OK ] / [WARN] / [FAIL] lines of the script log. */
function logLineClass(line: string): string {
  if (line.includes('[FAIL]') || line.startsWith('ERROR')) return 'text-red-400';
  if (line.includes('[WARN]')) return 'text-yellow-300';
  if (line.includes('[ OK ]')) return 'text-green-400';
  if (line.startsWith('==')) return 'text-white font-semibold';
  return 'text-gray-300';
}

export const BuildArchiDocPage = () => {
  const { t } = useTranslation();

  const [mode, setMode] = useState<ArchiDocMode>('script');
  const [file, setFile] = useState<File | null>(null);
  const [fileError, setFileError] = useState<string | null>(null);
  const fileInputRef = useRef<HTMLInputElement | null>(null);

  // AI providers (ai mode)
  const [providers, setProviders] = useState<AvailableProvider[]>([]);
  const [loadingProviders, setLoadingProviders] = useState(true);
  const [providerId, setProviderId] = useState<AIProviderId | ''>('');
  const [instructions, setInstructions] = useState('');

  // Generation
  const [running, setRunning] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [scriptResult, setScriptResult] = useState<ScriptBuildResponse | null>(null);
  const [aiResult, setAiResult] = useState<AIBuildResponse | null>(null);
  const [downloading, setDownloading] = useState<ArchiDocExportFormat | 'script' | null>(null);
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

  const resetResults = () => {
    setError(null);
    setScriptResult(null);
    setAiResult(null);
    setDownloadError(null);
  };

  const handleModeChange = (next: ArchiDocMode) => {
    setMode(next);
    resetResults();
    // Keep the selected file only if it is still accepted by the new mode.
    if (file && !isAcceptedArchiDocFile(file.name, next)) {
      setFile(null);
      setFileError(null);
      if (fileInputRef.current) fileInputRef.current.value = '';
    }
  };

  const handleFileChange = (e: React.ChangeEvent<HTMLInputElement>) => {
    const selected = e.target.files?.[0] ?? null;
    resetResults();
    if (!selected) {
      setFile(null);
      return;
    }
    if (!isAcceptedArchiDocFile(selected.name, mode)) {
      setFile(null);
      setFileError(`${t('page.buildArchiDoc.file.invalidType')} ${ARCHI_DOC_EXTENSIONS[mode].join(', ')}`);
      if (fileInputRef.current) fileInputRef.current.value = '';
      return;
    }
    setFileError(null);
    setFile(selected);
  };

  const noProvider = !loadingProviders && providers.length === 0;
  const generateDisabled = running || !file || (mode === 'ai' && (!providerId || noProvider));

  const handleGenerate = async () => {
    if (!file) {
      setFileError(t('page.buildArchiDoc.file.required'));
      return;
    }
    resetResults();
    setRunning(true);
    try {
      if (mode === 'script') {
        setScriptResult(await archiDocService.buildWithScript(file));
      } else if (providerId) {
        setAiResult(await archiDocService.buildWithAI(file, providerId, instructions));
      }
    } catch (err) {
      const message = await extractArchiDocError(err);
      setError(message ? `${t('page.buildArchiDoc.error.generate')} (${message})` : t('page.buildArchiDoc.error.generate'));
    } finally {
      setRunning(false);
    }
  };

  const handleScriptDownload = async () => {
    if (!scriptResult?.job_id) return;
    setDownloading('script');
    setDownloadError(null);
    try {
      await archiDocService.downloadScriptOutput(
        scriptResult.job_id,
        scriptResult.output_filename ?? 'Document-architecture-VCF-OPCP.docx',
      );
    } catch {
      setDownloadError(t('page.buildArchiDoc.error.download'));
    } finally {
      setDownloading(null);
    }
  };

  const handleAIDownload = async (format: ArchiDocExportFormat) => {
    if (!aiResult) return;
    setDownloading(format);
    setDownloadError(null);
    try {
      await archiDocService.exportAIResult(aiResult.content, aiResult.source_name, format);
    } catch {
      setDownloadError(t('page.buildArchiDoc.error.download'));
    } finally {
      setDownloading(null);
    }
  };

  const handleCopy = async () => {
    if (!aiResult) return;
    try {
      await navigator.clipboard.writeText(aiResult.content);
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

      {/* ---- Section 1: generation method ---- */}
      <section className="card p-6 mb-5">
        <h2 className="text-lg font-semibold text-[#000E9C] mb-3">{t('page.buildArchiDoc.section.mode')}</h2>
        <div className="space-y-3">
          {(['script', 'ai'] as const).map((m) => (
            <label key={m} className="flex items-start gap-2 text-sm text-gray-700 cursor-pointer">
              <input
                type="radio"
                name="build-archi-doc-mode"
                value={m}
                checked={mode === m}
                onChange={() => handleModeChange(m)}
                className="mt-0.5 text-[#000E9C] focus:ring-[#4949FF]"
              />
              <span>
                <span className="font-medium">{t(`page.buildArchiDoc.mode.${m}`)}</span>
                <span className="block text-gray-500">{t(`page.buildArchiDoc.mode.${m}.help`)}</span>
              </span>
            </label>
          ))}
        </div>
      </section>

      {/* ---- Section 2: input file ---- */}
      <section className="card p-6 mb-5">
        <h2 className="text-lg font-semibold text-[#000E9C] mb-3">{t('page.buildArchiDoc.section.file')}</h2>
        <p className="text-sm text-gray-600 mb-3">{t(`page.buildArchiDoc.file.help.${mode}`)}</p>
        <input
          ref={fileInputRef}
          type="file"
          accept={ARCHI_DOC_EXTENSIONS[mode].join(',')}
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

      {/* ---- Section 3 (ai mode): provider + instructions ---- */}
      {mode === 'ai' && (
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
      )}

      {/* ---- Section 4: generation & download ---- */}
      <section className="card p-6 mb-5">
        <h2 className="text-lg font-semibold text-[#000E9C] mb-3">{t('page.documentAdapter.section.generate')}</h2>
        <div className="flex items-center gap-3">
          <button type="button" onClick={() => void handleGenerate()} disabled={generateDisabled} className={primaryBtn}>
            {running ? t('page.documentAdapter.generating') : t('page.documentAdapter.generate')}
          </button>
          {running && (
            <span role="status" aria-live="polite" className="text-sm text-gray-600">
              {t(`page.buildArchiDoc.running.${mode}`)}
            </span>
          )}
        </div>

        {error && (
          <div className="mt-3 bg-red-50 border border-red-200 text-red-700 px-3 py-2 rounded text-sm">{error}</div>
        )}

        {scriptResult && (
          <div className="mt-5">
            <div
              className={
                scriptResult.success
                  ? 'bg-green-50 border border-green-200 text-green-800 px-3 py-2 rounded text-sm'
                  : scriptResult.job_id
                    ? 'bg-yellow-50 border border-yellow-200 text-yellow-800 px-3 py-2 rounded text-sm'
                    : 'bg-red-50 border border-red-200 text-red-700 px-3 py-2 rounded text-sm'
              }
            >
              {scriptResult.success
                ? t('page.buildArchiDoc.script.success')
                : scriptResult.job_id
                  ? t('page.buildArchiDoc.script.partial')
                  : t('page.buildArchiDoc.script.failed')}
            </div>
            {scriptResult.job_id && (
              <button
                type="button"
                onClick={() => void handleScriptDownload()}
                disabled={downloading !== null}
                className={`${primaryBtn} mt-3`}
              >
                {downloading === 'script'
                  ? t('page.documentAdapter.generating')
                  : `${t('page.documentAdapter.download.docx')} — ${scriptResult.output_filename ?? ''}`}
              </button>
            )}
            <h3 className="text-sm font-semibold text-gray-700 mt-4 mb-2">
              {t('page.buildArchiDoc.script.log')} (exit {scriptResult.exit_code})
            </h3>
            <pre className="bg-gray-900 rounded p-3 text-xs overflow-x-auto max-h-[28rem] overflow-y-auto">
              {scriptResult.log.split('\n').map((line, i) => (
                <div key={i} className={logLineClass(line)}>
                  {line || ' '}
                </div>
              ))}
            </pre>
          </div>
        )}

        {aiResult && (
          <div className="mt-5">
            <p className="text-xs text-gray-500 mb-2">
              {aiResult.template_name} + {aiResult.source_name} — {aiResult.ai_provider},{' '}
              {aiResult.processing_time.toFixed(1)} s
            </p>
            <div className="border border-gray-200 rounded p-4 bg-white">
              <MarkdownRenderer content={aiResult.content} />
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
                  onClick={() => void handleAIDownload(fmt)}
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
