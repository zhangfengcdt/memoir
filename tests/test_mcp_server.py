# SPDX-License-Identifier: Apache-2.0
"""Smoke tests for the memoir MCP server.

Exercises the tool logic (LLM-free) and the MCP registration/dispatch layer.
Skipped entirely when the optional ``mcp`` SDK isn't installed.
"""

import asyncio
import json
import os
import subprocess

import pytest

pytest.importorskip("mcp")  # optional extra; skip if not installed

from memoir.mcp import server as S

_FACTS = [
    ("Feng prefers dark mode in all apps", "preferences.ui.theme"),
    ("Allergic to penicillin", "profile.personal.health"),
]


def _populate(store: str) -> None:
    S.ensure_store(store)
    for content, path in _FACTS:
        # LLM-free write with an explicit taxonomy path.
        subprocess.run(
            ["memoir", "-s", store, "remember", content, "-p", path, "-n", "default"],
            capture_output=True,
            check=False,
        )


@pytest.fixture
def store(tmp_path):
    s = str(tmp_path / "store")
    _populate(s)
    return s


def test_ensure_store_idempotent(tmp_path):
    s = str(tmp_path / "s")
    S.ensure_store(s)
    S.ensure_store(s)  # second call must not raise
    assert os.path.isdir(os.path.join(s, ".git"))


def test_resolve_store_path_default(monkeypatch):
    monkeypatch.delenv("MEMOIR_STORE", raising=False)
    assert S.resolve_store_path() == S.DEFAULT_STORE
    monkeypatch.setenv("MEMOIR_STORE", "/tmp/x")
    assert S.resolve_store_path() == "/tmp/x"


def test_recall_llm_free_ranks_by_query(store):
    out = S.recall(store, "dark mode theme")
    assert out["success"]
    keys = [m["key"] for m in out["memories"]]
    assert "preferences.ui.theme" in keys
    # taxonomy namespace is excluded from recall
    assert all(m["namespace"] != "taxonomy" for m in out["memories"])


def test_status_and_branches(store):
    assert S.status(store)["branch"] == "main"
    assert "main" in S.branches(store)["branches"]


def _checkout_payload(srv, target: str, create: bool = False) -> dict:
    result = asyncio.run(
        srv.call_tool("memoir_checkout", {"target": target, "create": create})
    )
    block = result[0]
    text = block.text if hasattr(block, "text") else block["text"]
    return json.loads(text)


def test_mcp_checkout_existing_branch(store):
    from memoir.services.branch_service import BranchService

    service = BranchService(store)
    assert service.checkout("feature/existing", create_if_missing=True).success
    assert service.checkout("main").success

    srv = S.build_server(store)
    payload = _checkout_payload(srv, "feature/existing", create=False)

    assert payload["success"] is True
    assert payload["branch"] == "feature/existing"
    assert payload["current_branch"] == "feature/existing"
    assert payload["error"] is None
    assert S.branches(store)["current"] == "feature/existing"


def test_mcp_checkout_creates_missing_branch(store):
    srv = S.build_server(store)
    payload = _checkout_payload(srv, "feature/new", create=True)

    assert payload["success"] is True
    assert payload["branch"] == "feature/new"
    assert payload["current_branch"] == "feature/new"
    assert payload["error"] is None
    info = S.branches(store)
    assert "feature/new" in info["branches"]
    assert info["current"] == "feature/new"


def test_mcp_checkout_missing_branch_reports_error(store):
    srv = S.build_server(store)
    payload = _checkout_payload(srv, "missing/branch", create=False)

    assert payload["success"] is False
    assert payload["current_branch"] == ""
    assert "not found" in (payload["error"] or "").lower()
    assert S.branches(store)["current"] == "main"


def test_forget_removes_fact(store):
    res = asyncio.run(S.forget(store, "profile.personal.health"))
    assert res["success"]
    out = S.recall(store, "penicillin")
    assert all(m["key"] != "profile.personal.health" for m in out["memories"])


def test_recall_mode_default_and_env(monkeypatch, tmp_path):
    store = str(tmp_path / "s")
    S.ensure_store(store)

    def recall_mode_default(srv):
        async def run():
            tools = await srv.list_tools()
            recall = next(t for t in tools if t.name == "memoir_recall")
            schema = getattr(recall, "input_schema", None) or recall.inputSchema
            return schema["properties"]["mode"].get("default")

        return asyncio.run(run())

    monkeypatch.delenv("MEMOIR_MCP_RECALL_MODE", raising=False)
    monkeypatch.delenv("MEMOIR_MCP_SEMANTIC_RECALL", raising=False)
    assert S.default_recall_mode() == "lexical"
    assert recall_mode_default(S.build_server(store)) == "lexical"

    monkeypatch.setenv("MEMOIR_MCP_RECALL_MODE", "tiered")
    assert recall_mode_default(S.build_server(store)) == "tiered"

    monkeypatch.setenv("MEMOIR_MCP_RECALL_MODE", "single")
    assert recall_mode_default(S.build_server(store)) == "single"

    # Back-compat: the old boolean knob still selects single.
    monkeypatch.delenv("MEMOIR_MCP_RECALL_MODE", raising=False)
    monkeypatch.setenv("MEMOIR_MCP_SEMANTIC_RECALL", "1")
    assert S.default_recall_mode() == "single"


def test_summarize_and_get_drill(store):
    # depth 3 → full keys; the model would pick from these then memoir_get.
    s = S.summarize(store, depth=3)
    keys = list(s["namespaces"]["default"].keys())
    assert "preferences.ui.theme" in keys
    assert all(not k.startswith("metrics.") for k in keys)  # metrics excluded

    # depth 1 → top-level prefixes (drill step for large stores)
    s1 = S.summarize(store, depth=1)
    assert "preferences" in s1["namespaces"]["default"]

    # prefix narrows the branch
    sp = S.summarize(store, depth=3, prefix="preferences")
    assert all(k.startswith("preferences") for k in sp["namespaces"]["default"])

    # get fetches the chosen keys
    got = S.get_memories(store, ["preferences.ui.theme"], namespace="default")
    found = [i for i in got["items"] if i["found"]]
    assert found
    assert "dark mode" in found[0]["content"].lower()

    # missing key → found=False
    miss = S.get_memories(store, ["does.not.exist"], namespace="default")
    assert miss["items"][0]["found"] is False


def test_remember_refuses_secret(store):
    res = asyncio.run(
        S.remember(store, "password=supersecretvalue123", namespace="default")
    )
    assert res["success"] is False
    assert "Refused" in res.get("error", "")


def test_forget_missing_key_reports_not_found(store):
    res = asyncio.run(S.forget(store, "no.such.key"))

    assert res["success"] is False
    assert "not found" in res["error"].lower()


def test_remember_explicit_path_is_llm_free(store):
    # An explicit path skips classification, so this works without an API key.
    res = asyncio.run(
        S.remember(
            store,
            "uses the vim editor",
            namespace="default",
            path="preferences.tools.editor",
        )
    )
    assert res["success"] is True
    assert res["key"] == "preferences.tools.editor"
    got = S.get_memories(store, ["preferences.tools.editor"], namespace="default")
    assert got["items"][0]["found"] is True


def test_remember_failed_classification_reports_error(store, monkeypatch):
    from memoir.services.memory_service import MemoryService

    class FailingLLM:
        async def ainvoke(self, *_args, **_kwargs):
            raise RuntimeError("invalid x-api-key")

    monkeypatch.setattr(MemoryService, "_get_llm", lambda self: FailingLLM())

    res = asyncio.run(S.remember(store, "uses the vim editor", namespace="default"))

    assert res["success"] is False
    assert "invalid x-api-key" in res["error"]


def test_content_of_gates_non_blob_dicts():
    # v2 facet blob → projected; v1 content blob → content; a dict that is not
    # memory-blob-shaped must stringify whole (not collapse to "") so recall
    # text and lexical ranking are preserved.
    v2 = {
        "entries": [
            {"content": "a", "status": "active", "timestamp": 1.0},
            {"content": "b", "status": "active", "timestamp": 2.0},
        ],
        "content": "a\n\n[update] b",
    }
    assert S._content_of(v2) == "a\n\n[update] b"
    assert S._content_of({"content": "plain"}) == "plain"
    non_blob = {"value": {"nested": "record"}}
    assert S._content_of(non_blob) == str(non_blob)
    assert S._content_of("raw string") == "raw string"
    # A v1 blob whose top-level content is itself a dict must still return a
    # string (MCP callers expect content: str), matching the prior str(...).
    dict_content = {"content": {"raw_text": "x"}}
    assert S._content_of(dict_content) == str({"raw_text": "x"})
    assert isinstance(S._content_of(dict_content), str)


def test_fastmcp_registration_and_dispatch(store):
    srv = S.build_server(store)

    async def run():
        tools = await srv.list_tools()
        names = {t.name for t in tools}
        assert {
            "memoir_recall",
            "memoir_summarize",
            "memoir_get",
            "memoir_remember",
            "memoir_forget",
            "memoir_status",
            "memoir_branches",
            "memoir_checkout",
            "memoir_commits",
        } <= names
        ann = {t.name: t.annotations for t in tools}
        assert (
            getattr(ann["memoir_summarize"], "read_only_hint", None)
            or ann["memoir_summarize"].readOnlyHint
        ) is True
        assert (
            getattr(ann["memoir_get"], "read_only_hint", None)
            or ann["memoir_get"].readOnlyHint
        ) is True
        ann = {t.name: t.annotations for t in tools}
        assert (
            getattr(ann["memoir_recall"], "read_only_hint", None)
            or ann["memoir_recall"].readOnlyHint
        ) is True
        assert (
            getattr(ann["memoir_forget"], "destructive_hint", None)
            or ann["memoir_forget"].destructiveHint
        ) is True
        # dispatch a read-only tool through the FastMCP layer
        result = await srv.call_tool("memoir_status", {})
        assert result  # non-empty content
        return True

    assert asyncio.run(run())
