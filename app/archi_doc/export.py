"""Markdown -> Word rendering for the AI-updated archi documents.

Handles the subset the AI produces for the parameters template: headings,
paragraphs, bullet / numbered lists, pipe tables and **bold** / `code` spans.
"""
from __future__ import annotations

import io
import re

_TABLE_SEP_RE = re.compile(r"^\s*\|?\s*:?-{2,}:?\s*(\|\s*:?-{2,}:?\s*)*\|?\s*$")
_INLINE_RE = re.compile(r"(\*\*[^*]+\*\*|`[^`]+`)")


def _add_inline(paragraph, text: str) -> None:
    for part in _INLINE_RE.split(text):
        if not part:
            continue
        if part.startswith("**") and part.endswith("**"):
            paragraph.add_run(part[2:-2]).bold = True
        elif part.startswith("`") and part.endswith("`"):
            run = paragraph.add_run(part[1:-1])
            run.font.name = "Courier New"
        else:
            paragraph.add_run(part)


def _split_row(line: str) -> list[str]:
    line = line.strip()
    if line.startswith("|"):
        line = line[1:]
    if line.endswith("|") and not line.endswith("\\|"):
        line = line[:-1]
    cells = re.split(r"(?<!\\)\|", line)
    return [c.strip().replace("\\|", "|") for c in cells]


def render_markdown_docx(content: str) -> bytes:
    from docx import Document

    document = Document()
    lines = content.replace("\r\n", "\n").split("\n")
    i = 0
    while i < len(lines):
        line = lines[i]
        stripped = line.strip()

        # Pipe table: header row followed by a separator row.
        if stripped.startswith("|") and i + 1 < len(lines) and _TABLE_SEP_RE.match(lines[i + 1]):
            rows = [_split_row(line)]
            i += 2
            while i < len(lines) and lines[i].strip().startswith("|"):
                rows.append(_split_row(lines[i]))
                i += 1
            width = max(len(r) for r in rows)
            table = document.add_table(rows=len(rows), cols=width)
            table.style = "Table Grid"
            for r, row in enumerate(rows):
                for c in range(width):
                    cell = table.cell(r, c)
                    para = cell.paragraphs[0]
                    _add_inline(para, row[c] if c < len(row) else "")
                    if r == 0:
                        for run in para.runs:
                            run.bold = True
            document.add_paragraph()
            continue

        heading = re.match(r"^(#{1,6})\s+(.*)$", stripped)
        bullet = re.match(r"^(\s*)[-*•]\s+(.*)$", line)
        numbered = re.match(r"^\s*\d+[.)]\s+(.*)$", line)
        if heading:
            document.add_heading(heading.group(2).strip(" #"), level=min(len(heading.group(1)), 4))
        elif bullet:
            style = "List Bullet 2" if len(bullet.group(1)) >= 2 else "List Bullet"
            _add_inline(document.add_paragraph(style=style), bullet.group(2))
        elif numbered:
            _add_inline(document.add_paragraph(style="List Number"), numbered.group(1))
        elif stripped in ("---", "***"):
            pass
        elif stripped:
            _add_inline(document.add_paragraph(), stripped)
        i += 1

    buffer = io.BytesIO()
    document.save(buffer)
    return buffer.getvalue()
