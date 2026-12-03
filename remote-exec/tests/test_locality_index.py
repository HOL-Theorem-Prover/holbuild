import pytest

from remote_exec.coordinator import locality


def test_remembering_context_refreshes_it_before_oldest_key_eviction(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(locality, "MAX_THEORY_DEPS", 2)
    index = locality.LocalityIndex()
    index.remember_deps("pkg:a", "first")
    index.remember_deps("pkg:b", "second")

    assert index.remember_deps("pkg:a", "updated") == "first"
    index.remember_deps("pkg:c", "third")

    assert index.deps_key("pkg:a") == "updated"
    assert index.deps_key("pkg:b") is None
    assert index.deps_key("pkg:c") == "third"
