"""Service layer for the Build Archi Doc feature.

Two generation modes:

* :func:`build_with_script` runs ``build-architecture-document.sh --render``
  on an uploaded collected result (``.tar.gz`` / ``.tgz``) or on an uploaded
  ``parameters.json`` (wrapped into a data dir, passwords masked), against the
  generic architecture ``.docx`` template. The generated document is kept in a
  per-job temp dir and downloaded with :func:`get_job_output`.
* :func:`build_with_ai` sends the selected Word template of ``./templates``
  (:func:`list_templates`; the known ones map to :data:`DOC_TYPES`: Core,
  Core + CloudStore, Core + CloudStore + VCF) and the text of the source (an
  uploaded file, a ``.tar.gz`` archive or the files of a folder) to the
  selected AI provider, which returns the updated document as Markdown
  (exported like the Document Adapter).

Secrets never leave the backend: the password fields of a JSON file are masked
before being written to the data dir or sent to an AI provider.
"""
from __future__ import annotations

import asyncio
import io
import json
import re
import shutil
import tarfile
import tempfile
import time
import uuid
import zipfile
from dataclasses import dataclass
from pathlib import Path
from typing import Optional
from xml.etree import ElementTree as ET

from sqlalchemy.orm import Session

from app.document_adapter.extraction import extract_text
from app.document_adapter.service import ProviderAuthError, ProviderDisabledError
from app.logging_config import logger
from app.oracle.ai_providers import get_ai_provider
from app.oracle.provider_config import is_provider_enabled

try:  # pragma: no cover - openai is a hard dependency of the provider layer
    from openai import AuthenticationError as _OpenAIAuthError
    from openai import PermissionDeniedError as _OpenAIPermissionError
except Exception:  # pragma: no cover
    _OpenAIAuthError = ()  # type: ignore[assignment]
    _OpenAIPermissionError = ()  # type: ignore[assignment]

# ----------------------------------------------------------------------------
# Paths and limits
# ----------------------------------------------------------------------------
REPO_ROOT = Path(__file__).resolve().parents[2]
PUBLISH_DIR = REPO_ROOT / "docs" / "to_publish"
SCRIPT_PATH = PUBLISH_DIR / "scripts" / "build-architecture-document.sh"
DOCX_TEMPLATE_PATH = PUBLISH_DIR / "docs" / "Document-architecture-VCF-OPCP-generic-tf-OVHcloud.docx"
TEMPLATES_DIR = REPO_ROOT / "templates"


@dataclass(frozen=True)
class DocType:
    """A type of architecture document and its Word template in ``./templates``."""

    id: str
    label: str
    template: str
    export_stem: str

    @property
    def template_path(self) -> Path:
        return TEMPLATES_DIR / self.template


DOC_TYPES: dict[str, DocType] = {
    d.id: d
    for d in (
        DocType("core", "OPCP Core",
                "Document-architecture-OPCP-Core-template.docx", "Document-architecture-OPCP-Core"),
        DocType("core_cloudstore", "OPCP Core + CloudStore",
                "Document-architecture-OPCP-Core-CloudStore-template.docx",
                "Document-architecture-OPCP-Core-CloudStore"),
        DocType("core_cloudstore_vcf", "OPCP Core + CloudStore + VCF",
                "Document-architecture-OPCP-Core-CloudStore-VCF-template.docx",
                "Document-architecture-OPCP-Core-CloudStore-VCF"),
    )
}
DEFAULT_DOC_TYPE = "core_cloudstore_vcf"
# Doc type id of a template of ./templates that matches none of DOC_TYPES.
CUSTOM_DOC_TYPE = "custom"
TEMPLATE_EXTENSIONS = (".docx",)

JOBS_DIR = Path(tempfile.gettempdir()) / "opcp-archi-doc"
JOB_TTL_SECONDS = 3600
SCRIPT_TIMEOUT_SECONDS = 300
MAX_UPLOAD_BYTES = 20 * 1024 * 1024
MAX_AI_INPUT_CHARS = 60_000

# Same list as PASSWORD_FIELDS in build-architecture-document.sh.
PASSWORD_FIELDS = (
    "appliance_password",
    "appliance_xapikey",
    "vcf_master_password",
    "esxi_root_password",
)
MASK = "********"

SCRIPT_EXTENSIONS = (".json", ".tar.gz", ".tgz")
ARCHIVE_EXTENSIONS = (".tar.gz", ".tgz")
# Files read inside a source folder or a .tar.gz archive.
BUNDLE_EXTENSIONS = (
    ".json", ".txt", ".md", ".yaml", ".yml", ".csv", ".log", ".pdf", ".docx", ".odt",
)
AI_EXTENSIONS = BUNDLE_EXTENSIONS + ARCHIVE_EXTENSIONS
_TEXT_EXTENSIONS = (".txt", ".md", ".yaml", ".yml", ".csv", ".log")
MAX_BUNDLE_FILE_BYTES = 2 * 1024 * 1024
MAX_FOLDER_FILES = 500

_DOCX_MIME = "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
_ANSI_RE = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")
_JOB_ID_RE = re.compile(r"^[0-9a-f]{32}$")
# "password: xxx", "xapikey=xxx"... in free text inputs.
_SECRET_LINE_RE = re.compile(
    r"(?i)((?:password|passwd|secret|xapikey|api[_-]?key|token)[\w\"']*\s*[:=]\s*)(\"[^\"]*\"|'[^']*'|\S+)"
)


# ----------------------------------------------------------------------------
# Errors
# ----------------------------------------------------------------------------
class ArchiDocError(Exception):
    """Base error carrying a stable ``code`` and an HTTP status for the router."""

    code = "ARCHI_DOC_ERROR"
    status_code = 400

    def __init__(self, message: str, code: Optional[str] = None, status_code: Optional[int] = None):
        super().__init__(message)
        if code:
            self.code = code
        if status_code:
            self.status_code = status_code


@dataclass
class ScriptResult:
    job_id: Optional[str]
    output_filename: Optional[str]
    exit_code: int
    log: str
    success: bool


@dataclass
class AIResult:
    content: str
    source_name: str
    template_name: str
    ai_provider: str
    processing_time: float
    doc_type: str = DEFAULT_DOC_TYPE


# ----------------------------------------------------------------------------
# Helpers
# ----------------------------------------------------------------------------
def _lower_ext(filename: str, allowed: tuple[str, ...]) -> str:
    name = (filename or "").lower()
    for ext in sorted(allowed, key=len, reverse=True):
        if name.endswith(ext):
            return ext
    raise ArchiDocError(
        f"Unsupported file type: '{filename}'. Accepted: {', '.join(allowed)}",
        code="INVALID_FILE_TYPE",
    )


def _check_size(data: bytes) -> None:
    if not data:
        raise ArchiDocError("The uploaded file is empty", code="EMPTY_FILE")
    if len(data) > MAX_UPLOAD_BYTES:
        raise ArchiDocError(
            f"The uploaded file exceeds {MAX_UPLOAD_BYTES // (1024 * 1024)} MB",
            code="FILE_TOO_LARGE",
        )


def mask_params(params: dict) -> dict:
    """Return a copy of ``params`` with the password fields masked."""
    masked = dict(params)
    for field in PASSWORD_FIELDS:
        if masked.get(field) not in (None, ""):
            masked[field] = MASK
    return masked


def _parse_params_json(data: bytes) -> dict:
    try:
        params = json.loads(data.decode("utf-8-sig"))
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise ArchiDocError(f"Invalid JSON file: {exc}", code="INVALID_JSON") from exc
    if not isinstance(params, dict):
        raise ArchiDocError("The JSON file must contain a JSON object", code="INVALID_JSON")
    return params


def _safe_stem(name: str) -> str:
    stem = re.sub(r"(\.tar\.gz|\.[A-Za-z0-9]+)$", "", name or "")
    stem = re.sub(r"[^A-Za-z0-9._-]+", "_", stem).strip("_")
    return stem or "document"


def _cleanup_old_jobs() -> None:
    if not JOBS_DIR.is_dir():
        return
    limit = time.time() - JOB_TTL_SECONDS
    for job in JOBS_DIR.iterdir():
        try:
            if job.is_dir() and job.stat().st_mtime < limit:
                shutil.rmtree(job, ignore_errors=True)
        except OSError:
            pass


# ----------------------------------------------------------------------------
# Script mode
# ----------------------------------------------------------------------------
async def build_with_script(filename: str, data: bytes, user_id: str) -> ScriptResult:
    """Run ``build-architecture-document.sh --render`` on the uploaded file."""
    ext = _lower_ext(filename, SCRIPT_EXTENSIONS)
    _check_size(data)
    for path in (SCRIPT_PATH, DOCX_TEMPLATE_PATH):
        if not path.is_file():
            raise ArchiDocError(
                f"Server file missing: {path.name}", code="SERVER_FILE_MISSING", status_code=500
            )
    if not shutil.which("bash"):
        raise ArchiDocError("bash is not available on the server", code="SERVER_TOOL_MISSING", status_code=500)

    _cleanup_old_jobs()
    job_id = uuid.uuid4().hex
    job_dir = JOBS_DIR / job_id
    work_dir = job_dir / "work"
    work_dir.mkdir(parents=True, exist_ok=True)
    (job_dir / "owner").write_text(str(user_id), encoding="utf-8")

    if ext == ".json":
        params = mask_params(_parse_params_json(data))
        script_input = work_dir / "archdoc-data"
        script_input.mkdir()
        (script_input / "params.json").write_text(
            json.dumps(params, indent=2, ensure_ascii=False), encoding="utf-8"
        )
    else:
        script_input = work_dir / "result.tar.gz"
        script_input.write_bytes(data)

    output_filename = f"Document-architecture-VCF-OPCP-{_safe_stem(filename)}-{time.strftime('%Y%m%d')}.docx"
    output_path = job_dir / output_filename

    logger.info(f"Build Archi Doc (script) by user {user_id}: input={filename}, job={job_id}")
    proc = await asyncio.create_subprocess_exec(
        "bash", str(SCRIPT_PATH), "--render", str(script_input), str(DOCX_TEMPLATE_PATH), str(output_path),
        cwd=str(work_dir),
        stdout=asyncio.subprocess.PIPE,
        stderr=asyncio.subprocess.STDOUT,
    )
    try:
        stdout, _ = await asyncio.wait_for(proc.communicate(), timeout=SCRIPT_TIMEOUT_SECONDS)
    except asyncio.TimeoutError:
        proc.kill()
        await proc.wait()
        shutil.rmtree(job_dir, ignore_errors=True)
        raise ArchiDocError(
            f"The script did not finish within {SCRIPT_TIMEOUT_SECONDS}s", code="SCRIPT_TIMEOUT", status_code=504
        )
    finally:
        shutil.rmtree(work_dir, ignore_errors=True)

    log = _ANSI_RE.sub("", stdout.decode("utf-8", errors="replace"))
    exit_code = proc.returncode if proc.returncode is not None else -1
    has_output = output_path.is_file() and output_path.stat().st_size > 0
    logger.info(f"Build Archi Doc (script) job={job_id}: exit={exit_code}, output={has_output}")
    if not has_output:
        shutil.rmtree(job_dir, ignore_errors=True)

    return ScriptResult(
        job_id=job_id if has_output else None,
        output_filename=output_filename if has_output else None,
        exit_code=exit_code,
        log=log,
        success=exit_code == 0 and has_output,
    )


def get_job_output(job_id: str, user_id: str) -> Path:
    """Return the generated document of a job owned by ``user_id``."""
    if not _JOB_ID_RE.match(job_id or ""):
        raise ArchiDocError("Unknown job", code="JOB_NOT_FOUND", status_code=404)
    job_dir = JOBS_DIR / job_id
    owner = job_dir / "owner"
    if not owner.is_file() or owner.read_text(encoding="utf-8").strip() != str(user_id):
        raise ArchiDocError("Unknown job", code="JOB_NOT_FOUND", status_code=404)
    docs = sorted(job_dir.glob("*.docx"))
    if not docs:
        raise ArchiDocError("Generated document not found", code="JOB_NOT_FOUND", status_code=404)
    return docs[0]


# ----------------------------------------------------------------------------
# ODT -> Markdown-ish text
# ----------------------------------------------------------------------------
_NS = {
    "text": "urn:oasis:names:tc:opendocument:xmlns:text:1.0",
    "table": "urn:oasis:names:tc:opendocument:xmlns:table:1.0",
    "office": "urn:oasis:names:tc:opendocument:xmlns:office:1.0",
}


def _q(prefix: str, tag: str) -> str:
    return f"{{{_NS[prefix]}}}{tag}"


def _inline_text(el: ET.Element) -> str:
    parts: list[str] = []
    if el.text:
        parts.append(el.text)
    for child in el:
        if child.tag == _q("text", "s"):
            parts.append(" " * int(child.get(_q("text", "c"), "1")))
        elif child.tag == _q("text", "tab"):
            parts.append("\t")
        elif child.tag == _q("text", "line-break"):
            parts.append("\n")
        elif child.tag in (_q("text", "note"), _q("office", "annotation")):
            pass
        else:
            parts.append(_inline_text(child))
        if child.tail:
            parts.append(child.tail)
    return "".join(parts)


def _block_lines(el: ET.Element, out: list[str], list_depth: int = 0) -> None:
    for child in el:
        tag = child.tag
        if tag == _q("text", "h"):
            level = int(child.get(_q("text", "outline-level"), "1"))
            text = _inline_text(child).strip()
            if text:
                out.extend(["", f"{'#' * min(max(level, 1), 6)} {text}", ""])
        elif tag == _q("text", "p"):
            text = _inline_text(child).strip()
            if text:
                prefix = "  " * (list_depth - 1) + "- " if list_depth else ""
                out.append(prefix + text)
        elif tag == _q("text", "list"):
            _block_lines(child, out, list_depth + 1)
        elif tag in (_q("text", "list-item"), _q("text", "section")):
            _block_lines(child, out, list_depth)
        elif tag == _q("table", "table"):
            rows: list[list[str]] = []
            for row in child.iter(_q("table", "table-row")):
                cells = []
                for cell in row.findall(_q("table", "table-cell")):
                    sub: list[str] = []
                    _block_lines(cell, sub)
                    cells.append(" ".join(s.strip() for s in sub if s.strip()).replace("|", "\\|"))
                if any(cells):
                    rows.append(cells)
            if rows:
                width = max(len(r) for r in rows)
                rows = [r + [""] * (width - len(r)) for r in rows]
                out.append("")
                out.append("| " + " | ".join(rows[0]) + " |")
                out.append("|" + "---|" * width)
                out.extend("| " + " | ".join(r) + " |" for r in rows[1:])
                out.append("")
        elif tag == _q("text", "table-of-content"):
            continue  # regenerated by the word processor
        else:
            _block_lines(child, out, list_depth)


def odt_to_text(data: bytes) -> str:
    """Extract an ``.odt`` document as Markdown-ish text (headings, lists, tables)."""
    try:
        with zipfile.ZipFile(io.BytesIO(data)) as zf:
            content = zf.read("content.xml")
    except (zipfile.BadZipFile, KeyError) as exc:
        raise ArchiDocError(f"Invalid ODT file: {exc}", code="INVALID_ODT") from exc
    root = ET.fromstring(content)
    body = root.find(f"{_q('office', 'body')}/{_q('office', 'text')}")
    lines: list[str] = []
    _block_lines(body if body is not None else root, lines)
    text = "\n".join(lines)
    return re.sub(r"\n{3,}", "\n\n", text).strip()


# ----------------------------------------------------------------------------
# DOCX -> Markdown-ish text (architecture templates: tables matter)
# ----------------------------------------------------------------------------
_W_NS = "http://schemas.openxmlformats.org/wordprocessingml/2006/main"


def _w(tag: str) -> str:
    return f"{{{_W_NS}}}{tag}"


def _docx_par_text(p) -> str:
    parts: list[str] = []
    for el in p.iter():
        if el.tag == _w("t") and el.text:
            parts.append(el.text)
        elif el.tag == _w("tab"):
            parts.append("\t")
        elif el.tag in (_w("br"), _w("cr")):
            parts.append(" ")
    return "".join(parts).strip()


def docx_to_text(data: bytes) -> str:
    """Extract a ``.docx`` document as Markdown-ish text, in document order.

    Headings become ``#`` titles, list paragraphs ``-`` items and tables
    Markdown tables (a 1x1 table, used for callouts and code blocks, is kept as
    plain text). Unlike the Document Adapter extraction, tables are not lost.
    """
    try:
        import docx  # python-docx
        from docx.table import Table
        from docx.text.paragraph import Paragraph
    except ImportError as exc:  # pragma: no cover - python-docx is in requirements.txt
        raise ArchiDocError("python-docx is not installed on the server", code="SERVER_TOOL_MISSING",
                            status_code=500) from exc
    try:
        document = docx.Document(io.BytesIO(data))
    except Exception as exc:
        raise ArchiDocError(f"Invalid Word file: {exc}", code="INVALID_DOCX") from exc

    lines: list[str] = []
    for el in document.element.body.iterchildren():
        if el.tag == _w("p"):
            p = Paragraph(el, document)
            text = _docx_par_text(el)
            if not text:
                continue
            style = (p.style.name if p.style is not None else "") or ""
            m = re.match(r"Heading (\d)", style)
            if m:
                lines.extend(["", f"{'#' * int(m.group(1))} {text}", ""])
            elif style.startswith("List"):
                lines.append(f"- {text}")
            else:
                lines.append(text)
        elif el.tag == _w("tbl"):
            table = Table(el, document)
            rows = []
            for row in table.rows:
                cells, seen = [], set()
                for cell in row.cells:
                    if id(cell._tc) in seen:     # merged cell repeated by python-docx
                        continue
                    seen.add(id(cell._tc))
                    cells.append([t for t in (_docx_par_text(q) for q in cell._tc.iter(_w("p"))) if t])
                if any(cells):
                    rows.append(cells)
            if not rows:
                continue
            if len(rows) == 1 and len(rows[0]) == 1:   # callout or code block
                lines.extend([""] + rows[0][0] + [""])
                continue
            rows = [[" / ".join(c).replace("|", "\\|") for c in r] for r in rows]
            width = max(len(r) for r in rows)
            rows = [r + [""] * (width - len(r)) for r in rows]
            lines.append("")
            lines.append("| " + " | ".join(rows[0]) + " |")
            lines.append("|" + "---|" * width)
            lines.extend("| " + " | ".join(r) + " |" for r in rows[1:])
            lines.append("")
    return re.sub(r"\n{3,}", "\n\n", "\n".join(lines)).strip()


def get_doc_type(doc_type: Optional[str]) -> DocType:
    """Return the document type, or raise ``INVALID_DOC_TYPE``."""
    found = DOC_TYPES.get(doc_type or DEFAULT_DOC_TYPE)
    if found is None:
        raise ArchiDocError(
            f"Unknown document type: '{doc_type}'. Accepted: {', '.join(DOC_TYPES)}",
            code="INVALID_DOC_TYPE",
        )
    return found


@dataclass(frozen=True)
class TemplateInfo:
    """A Word template of ``./templates`` offered on the page."""

    name: str
    doc_type: Optional[str]  # id of the matching DOC_TYPES entry, else None
    size: int


def list_templates() -> list[TemplateInfo]:
    """The Word templates of ``./templates`` (hidden and Office lock files skipped)."""
    if not TEMPLATES_DIR.is_dir():
        return []
    known = {d.template: d.id for d in DOC_TYPES.values()}
    return [
        TemplateInfo(p.name, known.get(p.name), p.stat().st_size)
        for p in sorted(TEMPLATES_DIR.iterdir(), key=lambda p: p.name.lower())
        if p.is_file()
        and p.suffix.lower() in TEMPLATE_EXTENSIONS
        and not p.name.startswith((".", "~$"))
    ]


def resolve_template(name: str) -> DocType:
    """Return the document type of a template of ``./templates``.

    ``name`` must be one of :func:`list_templates` (never a path). A template
    matching no entry of :data:`DOC_TYPES` gets a generic ``custom`` type.
    """
    match = next((t for t in list_templates() if t.name == name), None)
    if match is None:
        raise ArchiDocError(f"Unknown template: '{name}'", code="INVALID_TEMPLATE")
    if match.doc_type:
        return DOC_TYPES[match.doc_type]
    stem = re.sub(r"(?i)[-_ ]?template$", "", Path(name).stem) or "Document-architecture"
    return DocType(CUSTOM_DOC_TYPE, stem.replace("-", " ").replace("_", " "), name, _safe_stem(stem))


# ----------------------------------------------------------------------------
# AI mode
# ----------------------------------------------------------------------------
def _mask_free_text(text: str) -> str:
    return _SECRET_LINE_RE.sub(lambda m: m.group(1) + MASK, text)


def _clean_rel_path(path: str) -> str:
    """Normalise a path inside a folder/archive (used as a label only, never on disk)."""
    parts = [p for p in re.split(r"[\\/]+", path or "") if p not in ("", ".", "..")]
    return "/".join(parts)


def _bundle_to_text(entries: list[tuple[str, bytes]]) -> str:
    """Text of the readable files of a source folder or archive (secrets masked).

    Hidden files, unsupported types, empty or too large files are skipped; a
    file that cannot be read is skipped with a warning.
    """
    parts: list[tuple[str, str]] = []
    for raw_path, raw in entries:
        path = _clean_rel_path(raw_path)
        name = path.rsplit("/", 1)[-1]
        if not path or any(seg.startswith(".") for seg in path.split("/")):
            continue
        if not raw or len(raw) > MAX_BUNDLE_FILE_BYTES:
            continue
        try:
            text = _file_to_text(name, _lower_ext(name, BUNDLE_EXTENSIONS), raw)
        except ArchiDocError:
            continue
        except Exception as exc:  # a corrupt PDF/Word file must not fail the whole bundle
            logger.warning(f"Build Archi Doc: cannot read '{path}': {exc}")
            continue
        if text.strip():
            parts.append((path, text))

    def _rank(path: str) -> int:
        # params.json and manifest first: they matter most when truncating.
        name = path.rsplit("/", 1)[-1].lower()
        return 0 if name in ("params.json", "parameters.json") else 1 if "manifest" in name else 2

    parts.sort(key=lambda p: (_rank(p[0]), p[0]))
    return "\n\n".join(f"### {path}\n{text}" for path, text in parts)


def _tar_to_text(data: bytes) -> str:
    """Read the useful files of a collected result without extracting to disk."""
    entries: list[tuple[str, bytes]] = []
    try:
        with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as tf:
            for member in tf.getmembers():
                if not member.isfile() or member.size > MAX_BUNDLE_FILE_BYTES:
                    continue
                fh = tf.extractfile(member)
                if fh is not None:
                    entries.append((member.name, fh.read()))
    except tarfile.TarError as exc:
        raise ArchiDocError(f"Invalid .tar.gz file: {exc}", code="INVALID_ARCHIVE") from exc
    return _bundle_to_text(entries)


def folder_to_text(files: list[tuple[str, bytes]]) -> tuple[str, str]:
    """Return ``(folder name, text)`` for the files of a source folder.

    ``files`` holds ``(relative path, content)`` pairs, the relative path
    starting with the selected folder name (``webkitRelativePath``).
    """
    if not files:
        raise ArchiDocError("The selected folder is empty", code="EMPTY_FILE")
    if len(files) > MAX_FOLDER_FILES:
        raise ArchiDocError(
            f"The folder has too many files ({len(files)} > {MAX_FOLDER_FILES})", code="TOO_MANY_FILES"
        )
    if sum(len(data) for _, data in files) > MAX_UPLOAD_BYTES:
        raise ArchiDocError(
            f"The folder exceeds {MAX_UPLOAD_BYTES // (1024 * 1024)} MB", code="FILE_TOO_LARGE"
        )
    roots = {_clean_rel_path(path).split("/", 1)[0] for path, _ in files}
    name = roots.pop() if len(roots) == 1 else "folder"
    return name, _bundle_to_text(files)


def _file_to_text(filename: str, ext: str, data: bytes) -> str:
    """Text of one (non-archive) input file, secrets masked."""
    if ext == ".json":
        try:
            params = _parse_params_json(data)
            return json.dumps(mask_params(params), indent=2, ensure_ascii=False)
        except ArchiDocError:
            return _mask_free_text(data.decode("utf-8", errors="replace"))
    if ext == ".odt":
        return _mask_free_text(odt_to_text(data))
    if ext == ".pdf":
        return _mask_free_text(extract_text(data, "application/pdf"))
    if ext == ".docx":
        return _mask_free_text(extract_text(data, _DOCX_MIME))
    return _mask_free_text(data.decode("utf-8", errors="replace"))


def input_to_text(filename: str, data: bytes) -> str:
    """Return the text sent to the AI for the uploaded file (secrets masked)."""
    ext = _lower_ext(filename, AI_EXTENSIONS)
    _check_size(data)
    if ext in ARCHIVE_EXTENSIONS:
        return _tar_to_text(data)
    return _file_to_text(filename, ext, data)


def build_ai_prompt(
    template_text: str,
    input_name: str,
    input_text: str,
    instructions: Optional[str],
    doc_type: Optional[DocType] = None,
) -> str:
    doc_type = doc_type or get_doc_type(None)
    if len(input_text) > MAX_AI_INPUT_CHARS:
        input_text = input_text[:MAX_AI_INPUT_CHARS] + "\n[... truncated ...]"
    extra = f"\n\nAdditional instructions from the user:\n{instructions.strip()}" if instructions and instructions.strip() else ""
    scope = {
        "core": "OPCP Core only (control plane, TOR, Ironic bare metal nodes, Neutron networks of the OpenStack "
                "projects). There is no CloudStore and no VCF in this deployment: do not add them.",
        "core_cloudstore": "OPCP Core with the CloudStore node (Deployer/tofu). There is no VCF in this deployment: "
                           "do not add VCF domains, ESXi or NSX.",
        "core_cloudstore_vcf": "OPCP Core with CloudStore (Deployer/tofu) driving a VMware Cloud Foundation (VCF) "
                               "deployment (management and workload domains).",
        CUSTOM_DOC_TYPE: "the components described by the template itself: do not add components the template "
                         "does not cover.",
    }[doc_type.id]
    return f"""You are an OVHcloud OPCP solution architect.

Your task: produce an UPDATED version of the architecture document template "{doc_type.label}" below, filled in with the values found in the user's input "{input_name}" (a file, or the files of a folder or archive, each introduced by a "### <path>" line).
Scope of the document: {scope}

Rules:
- Keep the exact structure of the template: same title, same sections and headings in the same order, same tables with the same columns.
- The template contains generic example values (example.com domain, 10.10.x.x addresses, VLANs, port numbers, node names and counts). Replace each of them with the matching value of the input file; match parameters by name (JSON keys usually match the parameter names).
- When the input has no value for an item, keep the template example value and list it in the review notes as "to be confirmed".
- Never invent values (UUIDs, IPs, VLANs, names). Never write a password or secret: write "{MASK}" (generated or provided out of band).
- Set the version date of the cover page to today's date ({time.strftime('%d/%m/%Y')}).
- At the end, add a section "## Review notes" listing: the values taken from the input file, the example values still to be confirmed, and any inconsistency you notice (e.g. a VLAN that does not match, an IP outside its subnet, overlapping subnets).
- Answer with the full updated document only, in Markdown (headings, lists, tables). No preamble, no code fence around the whole document.{extra}

===== TEMPLATE: {doc_type.template} =====
{template_text}

===== INPUT FILE: {input_name} =====
{input_text}
"""


async def build_with_ai(
    db: Session,
    filename: str,
    data: bytes,
    provider_id: str,
    instructions: Optional[str],
    user_id: str,
    doc_type: Optional[str] = None,
    template: Optional[str] = None,
    folder_files: Optional[list[tuple[str, bytes]]] = None,
) -> AIResult:
    """Update a Word architecture template with the AI provider.

    The template is ``template`` (a file name of ``./templates``) when given,
    else the template of ``doc_type``. The input is either one uploaded file
    (``filename``/``data``, possibly a ``.tar.gz`` archive) or the files of a
    source folder (``folder_files``: ``(relative path, content)`` pairs).
    """
    dtype = resolve_template(template) if template else get_doc_type(doc_type)
    if not is_provider_enabled(db, provider_id):
        raise ProviderDisabledError(provider_id)
    if not dtype.template_path.is_file():
        raise ArchiDocError(
            f"Server file missing: templates/{dtype.template}", code="SERVER_FILE_MISSING", status_code=500
        )

    if folder_files is not None:
        filename, input_text = folder_to_text(folder_files)
        filename = f"{filename}/"
    else:
        input_text = input_to_text(filename, data)
    if not input_text.strip():
        raise ArchiDocError("No text could be read from the uploaded file or folder", code="EMPTY_FILE")
    template_text = docx_to_text(dtype.template_path.read_bytes())
    prompt = build_ai_prompt(template_text, filename, input_text, instructions, dtype)

    logger.info(
        f"Build Archi Doc (ai) by user {user_id}: input={filename}, type={dtype.id}, provider={provider_id}, "
        f"prompt_chars={len(prompt)}"
    )
    start = time.perf_counter()
    try:
        result = await get_ai_provider(provider_id).query(
            question=prompt, context=None, temperature=0.2, max_tokens=8000
        )
    except (_OpenAIAuthError, _OpenAIPermissionError) as exc:
        logger.warning(f"Build Archi Doc (ai): provider '{provider_id}' refused the credentials ({type(exc).__name__})")
        raise ProviderAuthError(provider_id) from exc

    content = (result or {}).get("answer") or ""
    # Some models wrap the whole answer in a ```markdown fence.
    fenced = re.match(r"^\s*```(?:markdown|md)?\s*\n(.*)\n```\s*$", content, re.S)
    if fenced:
        content = fenced.group(1)
    if not content.strip():
        raise ArchiDocError("The AI provider returned an empty answer", code="EMPTY_AI_ANSWER", status_code=502)

    return AIResult(
        content=content,
        source_name=filename,
        template_name=dtype.template,
        ai_provider=provider_id,
        processing_time=time.perf_counter() - start,
        doc_type=dtype.id,
    )


def build_ai_export_filename(
    source_name: str, fmt: str, doc_type: Optional[str] = None, template: Optional[str] = None
) -> str:
    ext = "docx" if fmt == "docx" else "pdf"
    dtype = resolve_template(template) if template else get_doc_type(doc_type)
    return f"{dtype.export_stem}__{_safe_stem(source_name.rstrip('/'))}.{ext}"
