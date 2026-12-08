"""Unit tests for the Claude CLI AI provider (``claude -p``)."""
import asyncio

import pytest

import app.oracle.ai_providers as ai_providers
from app.oracle.ai_providers import ClaudeAIProvider, get_ai_provider
from app.models.ai_provider_config import AI_PROVIDER_IDS, DEFAULT_PROVIDER_ENABLED


class _FakeProcess:
    """Stand-in for an asyncio subprocess that records what was sent on stdin."""

    def __init__(self, stdout: bytes = b"reponse", stderr: bytes = b"", returncode: int = 0):
        self._stdout = stdout
        self._stderr = stderr
        self.returncode = returncode
        self.stdin_data = None

    async def communicate(self, input=None):
        self.stdin_data = input
        return self._stdout, self._stderr

    def kill(self):  # pragma: no cover - only used on timeout paths
        pass


def _patch_exec(monkeypatch, process):
    captured = {}

    async def fake_exec(*args, **kwargs):
        captured["args"] = args
        captured["kwargs"] = kwargs
        return process

    monkeypatch.setattr(ai_providers.asyncio, "create_subprocess_exec", fake_exec)
    return captured


def test_claude_provider_runs_claude_print_mode_with_prompt_on_stdin(monkeypatch):
    process = _FakeProcess(stdout=b"une reponse claude\n")
    captured = _patch_exec(monkeypatch, process)

    result = asyncio.run(ClaudeAIProvider().query("Ma question", context="Mon contexte"))

    assert captured["args"][0] == "claude"
    assert "-p" in captured["args"]
    # The prompt goes through stdin, not the command line.
    assert "Ma question" not in " ".join(captured["args"])
    assert process.stdin_data == "Contexte: Mon contexte\n\nQuestion: Ma question".encode()
    assert result["answer"] == "une reponse claude"
    assert result["provider"] == "claude"
    assert result["model"] == "claude-cli"


def test_claude_provider_raises_on_cli_failure(monkeypatch):
    _patch_exec(monkeypatch, _FakeProcess(stdout=b"", stderr=b"boom", returncode=1))

    with pytest.raises(Exception, match="Claude CLI a échoué: boom"):
        asyncio.run(ClaudeAIProvider().query("Q"))


def test_claude_provider_reports_missing_cli(monkeypatch):
    async def fake_exec(*args, **kwargs):
        raise FileNotFoundError("claude")

    monkeypatch.setattr(ai_providers.asyncio, "create_subprocess_exec", fake_exec)

    with pytest.raises(Exception, match="n'est pas installé"):
        asyncio.run(ClaudeAIProvider().query("Q"))


def test_claude_is_a_registered_provider_disabled_by_default():
    assert isinstance(get_ai_provider("claude"), ClaudeAIProvider)
    assert "claude" in AI_PROVIDER_IDS
    assert DEFAULT_PROVIDER_ENABLED["claude"] is False
