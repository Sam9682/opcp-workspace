"""Tests for the Build Archi Doc service (app/archi_doc)."""
import asyncio
import io
import json
import shutil
import tarfile

import pytest

from app.archi_doc import service
from app.archi_doc.export import render_markdown_docx


def test_mask_params_masks_password_fields_only():
    params = {"vcf_master_password": "S3cret", "esxi_root_password": "", "dns_zone": "z"}
    masked = service.mask_params(params)
    assert masked["vcf_master_password"] == service.MASK
    assert masked["esxi_root_password"] == ""
    assert masked["dns_zone"] == "z"
    assert params["vcf_master_password"] == "S3cret"  # input untouched


def test_input_to_text_never_leaks_secrets():
    data = json.dumps({"appliance_xapikey": "KEY123", "flavor_name": "vcf-flavor"}).encode()
    text = service.input_to_text("parameters.json", data)
    assert "KEY123" not in text and "vcf-flavor" in text

    free = service.input_to_text("notes.txt", b"esxi_root_password: hunter2\nvlan: 801")
    assert "hunter2" not in free and "vlan: 801" in free


def test_input_to_text_reads_collected_tarball():
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w:gz") as tf:
        for name, body in {
            "archdoc-data/params.json": json.dumps({"vcf_master_password": "x", "dns_zone": "cs01"}).encode(),
            "archdoc-data/manifest.txt": b"nodes: 4",
        }.items():
            info = tarfile.TarInfo(name)
            info.size = len(body)
            tf.addfile(info, io.BytesIO(body))
    text = service.input_to_text("result.tar.gz", buf.getvalue())
    assert "cs01" in text and "nodes: 4" in text and '"x"' not in text


def test_unsupported_extension_is_rejected():
    with pytest.raises(service.ArchiDocError) as exc:
        service.input_to_text("image.png", b"abc")
    assert exc.value.code == "INVALID_FILE_TYPE"


_ODT_SAMPLE = service.PUBLISH_DIR / "docs" / "OPCP - CloudStore VCF parameters_0.3.odt"


@pytest.mark.skipif(not _ODT_SAMPLE.is_file(), reason="ODT sample not present")
def test_odt_input_to_markdown():
    text = service.odt_to_text(_ODT_SAMPLE.read_bytes())
    assert "| Version | Author | Date | Notes |" in text
    assert "vcf_mgmt_network_name" in text


def test_doc_types_map_to_the_templates_folder():
    assert set(service.DOC_TYPES) == {"core", "core_cloudstore", "core_cloudstore_vcf"}
    for dtype in service.DOC_TYPES.values():
        assert dtype.template_path.parent == service.TEMPLATES_DIR
        assert dtype.template_path.is_file(), dtype.template_path
    assert service.get_doc_type(None).id == service.DEFAULT_DOC_TYPE


def test_unknown_doc_type_is_rejected():
    with pytest.raises(service.ArchiDocError) as exc:
        service.get_doc_type("vcf-only")
    assert exc.value.code == "INVALID_DOC_TYPE"


@pytest.mark.parametrize(
    "doc_type, present, absent",
    [
        ("core", "PROJET-A", "CLOUDSTORE"),
        ("core_cloudstore", "CLOUDSTORE", "VCF-MGT"),
        ("core_cloudstore_vcf", "VCF-MGT", None),
    ],
)
def test_docx_template_to_markdown_keeps_tables(doc_type, present, absent):
    dtype = service.get_doc_type(doc_type)
    text = service.docx_to_text(dtype.template_path.read_bytes())
    assert "| Zone | CIDR | VLAN | Rôle |" in text          # address plan table
    assert "# Plan d'adressage IP et VLAN" in text           # heading
    assert "openstack " in text                              # code block (1x1 table)
    assert present in text
    if absent:
        assert absent not in text


def test_ai_prompt_uses_the_selected_template():
    dtype = service.get_doc_type("core")
    prompt = service.build_ai_prompt("TEMPLATE BODY", "params.json", "{}", None, dtype)
    assert dtype.template in prompt and "no CloudStore and no VCF" in prompt
    assert "TEMPLATE BODY" in prompt


def test_ai_export_filename_follows_the_doc_type():
    assert service.build_ai_export_filename("p.json", "docx", "core") == "Document-architecture-OPCP-Core__p.docx"
    assert service.build_ai_export_filename("p.json", "pdf", "core_cloudstore_vcf").startswith(
        "Document-architecture-OPCP-Core-CloudStore-VCF__"
    )


def test_list_templates_reads_the_templates_folder(tmp_path, monkeypatch):
    monkeypatch.setattr(service, "TEMPLATES_DIR", tmp_path)
    for name in ("Document-architecture-OPCP-Core-template.docx", "My-Custom-template.docx",
                 "~$lock.docx", ".hidden.docx", "notes.txt"):
        (tmp_path / name).write_bytes(b"x")
    templates = service.list_templates()
    assert [t.name for t in templates] == [
        "Document-architecture-OPCP-Core-template.docx", "My-Custom-template.docx",
    ]
    assert [t.doc_type for t in templates] == ["core", None]


def test_resolve_template_known_custom_and_rejected(tmp_path, monkeypatch):
    monkeypatch.setattr(service, "TEMPLATES_DIR", tmp_path)
    (tmp_path / "Document-architecture-OPCP-Core-template.docx").write_bytes(b"x")
    (tmp_path / "My-Custom-template.docx").write_bytes(b"x")
    assert service.resolve_template("Document-architecture-OPCP-Core-template.docx").id == "core"
    custom = service.resolve_template("My-Custom-template.docx")
    assert custom.id == service.CUSTOM_DOC_TYPE and custom.export_stem == "My-Custom"
    assert custom.template_path == tmp_path / "My-Custom-template.docx"
    assert service.build_ai_export_filename("data/", "pdf", template="My-Custom-template.docx") == "My-Custom__data.pdf"
    prompt = service.build_ai_prompt("BODY", "data/", "{}", None, custom)
    assert "components described by the template itself" in prompt
    for bad in ("../app/config.py", "notes.txt", "missing.docx"):
        with pytest.raises(service.ArchiDocError) as exc:
            service.resolve_template(bad)
        assert exc.value.code == "INVALID_TEMPLATE"


def test_folder_to_text_reads_files_masks_secrets_and_skips_the_rest():
    files = [
        ("data/sub/notes.md", b"esxi_root_password: hunter2\nvlan: 801"),
        ("data/params.json", json.dumps({"vcf_master_password": "S3cret", "dns_zone": "cs01"}).encode()),
        ("data/.git/config.txt", b"hidden"),
        ("data/image.png", b"png"),
        ("data/big.log", b"x" * (service.MAX_BUNDLE_FILE_BYTES + 1)),
    ]
    name, text = service.folder_to_text(files)
    assert name == "data"
    assert text.startswith("### data/params.json")      # params.json first
    assert "cs01" in text and "vlan: 801" in text
    assert "S3cret" not in text and "hunter2" not in text
    assert "hidden" not in text and "### data/image.png" not in text and "big.log" not in text


def test_folder_to_text_limits():
    with pytest.raises(service.ArchiDocError) as exc:
        service.folder_to_text([])
    assert exc.value.code == "EMPTY_FILE"
    with pytest.raises(service.ArchiDocError) as exc:
        service.folder_to_text([(f"d/{i}.txt", b"x") for i in range(service.MAX_FOLDER_FILES + 1)])
    assert exc.value.code == "TOO_MANY_FILES"


def test_tarball_reads_all_supported_files():
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w:gz") as tf:
        for name, body in {"d/inventory.yaml": b"nodes: 6", "d/.secret.txt": b"nope"}.items():
            info = tarfile.TarInfo(name)
            info.size = len(body)
            tf.addfile(info, io.BytesIO(body))
    text = service.input_to_text("result.tgz", buf.getvalue())
    assert "nodes: 6" in text and "nope" not in text


def test_build_with_ai_from_folder_and_template(tmp_path, monkeypatch):
    template = service.DOC_TYPES["core"].template_path
    monkeypatch.setattr(service, "TEMPLATES_DIR", tmp_path)
    shutil.copy(template, tmp_path / "Custom-template.docx")
    monkeypatch.setattr(service, "is_provider_enabled", lambda db, pid: True)
    seen = {}

    class _Provider:
        async def query(self, question, context=None, temperature=0.7, max_tokens=2000):
            seen["prompt"] = question
            return {"answer": "# Updated"}

    monkeypatch.setattr(service, "get_ai_provider", lambda pid: _Provider())
    result = asyncio.run(service.build_with_ai(
        None, "", b"", "claude", None, "u1",
        template="Custom-template.docx", folder_files=[("data/params.json", b'{"dns_zone": "cs01"}')],
    ))
    assert result.content == "# Updated"
    assert result.template_name == "Custom-template.docx" and result.doc_type == service.CUSTOM_DOC_TYPE
    assert result.source_name == "data/"
    assert "### data/params.json" in seen["prompt"] and "cs01" in seen["prompt"]


def test_render_markdown_docx_handles_tables():
    from docx import Document

    md = "# Title\n\n| A | B |\n|---|---|\n| 1 | **2** |\n\n- item\n"
    doc = Document(io.BytesIO(render_markdown_docx(md)))
    assert doc.tables and doc.tables[0].cell(1, 1).text == "2"


@pytest.mark.skipif(
    not (service.SCRIPT_PATH.is_file() and service.DOCX_TEMPLATE_PATH.is_file() and shutil.which("jq")),
    reason="script, template or jq not available",
)
def test_build_with_script_from_json(tmp_path, monkeypatch):
    monkeypatch.setattr(service, "JOBS_DIR", tmp_path)
    data = json.dumps({"vcf_master_password": "S3cret", "dns_zone": "cs01.mdc.ma"}).encode()
    result = asyncio.run(service.build_with_script("params.json", data, "user-1"))
    assert result.job_id and result.output_filename
    assert "S3cret" not in result.log
    assert service.get_job_output(result.job_id, "user-1").is_file()
    with pytest.raises(service.ArchiDocError):
        service.get_job_output(result.job_id, "someone-else")


def _router_client(monkeypatch, tmp_path):
    from fastapi import FastAPI
    from fastapi.testclient import TestClient
    from app.archi_doc.router import router
    from app.auth.dependencies import get_current_user
    from app.database import get_db

    shutil.copy(service.DOC_TYPES["core"].template_path, tmp_path / "Document-architecture-OPCP-Core-template.docx")
    monkeypatch.setattr(service, "TEMPLATES_DIR", tmp_path)
    monkeypatch.setattr(service, "is_provider_enabled", lambda db, pid: True)
    calls = []

    class _Provider:
        async def query(self, question, context=None, temperature=0.7, max_tokens=2000):
            calls.append(question)
            return {"answer": "# Updated"}

    monkeypatch.setattr(service, "get_ai_provider", lambda pid: _Provider())
    app = FastAPI()
    app.include_router(router)
    app.dependency_overrides[get_current_user] = lambda: type("U", (), {"id": "u1"})()
    app.dependency_overrides[get_db] = lambda: None
    return TestClient(app), calls


def test_router_templates_and_folder_upload(monkeypatch, tmp_path):
    client, calls = _router_client(monkeypatch, tmp_path)
    listed = client.get("/api/archi-doc/templates").json()["templates"]
    assert listed == [{"name": "Document-architecture-OPCP-Core-template.docx", "doc_type": "core", "size": listed[0]["size"]}]

    resp = client.post(
        "/api/archi-doc/ai",
        data={"ai_provider": "claude", "template": "Document-architecture-OPCP-Core-template.docx",
              "paths": ["data/params.json", "data/sub/notes.txt"]},
        # Browsers may strip the directories from the file names: the paths field wins.
        files=[("files", ("params.json", b'{"dns_zone": "cs01"}')), ("files", ("notes.txt", b"vlan: 801"))],
    )
    assert resp.status_code == 200, resp.text
    body = resp.json()
    assert body["source_name"] == "data/" and body["doc_type"] == "core"
    assert "### data/sub/notes.txt" in calls[0]


def test_router_rejects_bad_template_and_ambiguous_source(monkeypatch, tmp_path):
    client, _ = _router_client(monkeypatch, tmp_path)
    resp = client.post("/api/archi-doc/ai", data={"ai_provider": "claude", "template": "../../etc/passwd"},
                       files=[("file", ("p.json", b"{}"))])
    assert resp.status_code == 400 and "INVALID_TEMPLATE" in resp.text
    resp = client.post("/api/archi-doc/ai", data={"ai_provider": "claude"})
    assert resp.status_code == 400 and "INVALID_SOURCE" in resp.text
