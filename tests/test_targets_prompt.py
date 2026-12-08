import pytest

from bitfluent import pricing, prompt, targets
from bitfluent.targets import Surface, resolve


@pytest.mark.parametrize(
    "surface,label,lab,model",
    [
        (Surface(bundle_id="com.anthropic.claudefordesktop"), "Model: Opus 5.5 Extra", "anthropic", "Claude Opus 5.5"),
        (Surface(bundle_id="com.anthropic.claudefordesktop"), "Sonnet 5.5", "anthropic", "Claude Sonnet 5.5"),
        (Surface(bundle_id="com.anthropic.claudefordesktop"), "", "anthropic", "Claude Opus 5.5"),
        (Surface(bundle_id="com.openai.codex"), "GPT-6 Astra Extra High", "openai", "GPT-6 Astra"),
        (Surface(bundle_id="com.openai.codex"), "GPT-6 Extra High", "openai", "GPT-6 Sol"),
        (Surface(bundle_id="com.openai.codex"), "GPT-6.2 Astra", "openai", "GPT-6.2 Astra"),
        (Surface(bundle_id="com.openai.codex"), "GPT-6.2 High", "openai", "GPT-6.2 Sol"),
        (Surface(bundle_id="com.openai.codex"), "", "openai", "GPT-6.2 Sol"),
        (Surface(bundle_id="com.openai.codex"), "GPT-5.6 Luna", "openai", "GPT-5.6 Luna"),
        (Surface(bundle_id="com.openai.codex"), "GPT-6 Pro", "openai", "GPT-6 Astra"),
        (Surface(url="https://gemini.google.com/app/1"), "", "google", "Gemini 4 Neon"),
        (Surface(url="https://gemini.google.com/app/1"), "3.8 Flash", "google", "Gemini 3.8 Flash"),
        (Surface(bundle_id="com.google.antigravity"), "", "google", "Gemini 4 Neon"),
        (Surface(bundle_id="com.openai.chat"), "GPT-6.1 Terra", "openai", "GPT-6.1 Terra"),
        (Surface(url="https://gemini.google.com/app/123"), "Hydrogen", "google", "Gemini 4 Hydrogen"),
        (Surface(url="https://gemini.google.com/app/123"), "Gemini 4 Neon", "google", "Gemini 4 Neon"),
        (Surface(url="https://www.claude.ai/chat/x"), "", "anthropic", "Claude Opus 5.5"),
        (Surface(url="https://grok.com/"), "", "xai", "Grok"),
        (Surface(bundle_id="com.apple.Terminal", terminal_process="/usr/local/bin/codex"), "", "openai", "GPT-6.2 Sol"),
        (Surface(bundle_id="com.apple.TextEdit", app_name="TextEdit"), "", "other", "an AI assistant"),
    ],
)
def test_resolve(surface, label, lab, model, monkeypatch):
    monkeypatch.setattr(targets, "configured_model", lambda tag: "")
    t = resolve(surface, label)
    assert (t.lab, t.model) == (lab, model)


def test_agent_modes_mention_file_access():
    t = resolve(Surface(bundle_id="com.openai.codex", app_mode="codex"))
    assert t.surface.startswith("Codex in the ChatGPT desktop app") and "files" in t.surface
    assert "files" in resolve(Surface(terminal_process="claude")).surface


def test_cache_key_is_short_and_stable():
    t = resolve(Surface(bundle_id="com.openai.codex", app_mode="codex"), "GPT-6 Astra")
    a = prompt.build(t, "g" * 10, "draft one")
    b = prompt.build(t, "g" * 10, "draft two", context="earlier turn")
    assert a.cache_key == b.cache_key and len(a.cache_key) <= 64
    assert a.system == b.system  # draft and context stay out of the cached prefix
    assert "<context>" in b.user and "<draft>" in b.user


def test_extract():
    draft = "um can you summarise this for me, thanks"
    assert (
        prompt.extract("<rewrite>Summarise this for me. Thanks.</rewrite>", draft) == "Summarise this for me. Thanks."
    )
    for bad in [
        "Here is a summary",
        "<rewrite></rewrite>",
        "<rewrite>Sure! Here's the summary: ...</rewrite>",
        "<rewrite>" + "word " * 400 + "</rewrite>",
    ]:
        with pytest.raises(prompt.RewriteRejected):
            prompt.extract(bad, draft)


def test_cost():
    usage = {"input_tokens": 100, "cached_input_tokens": 38_000, "cache_write_tokens": 0, "output_tokens": 100}
    assert pricing.cost("claude-opus-5-5", usage) == pytest.approx((100 * 4 + 38_000 * 0.2 + 100 * 20) / 1e6)
    assert pricing.cost("gemini-4-argon", {"input_tokens": 1_000_000}) == 4.0


def test_terminal_agent_uses_configured_model(monkeypatch):
    monkeypatch.setattr(targets, "configured_model", lambda tag: "gpt-6-astra" if tag == "codex" else "")
    t = resolve(Surface(terminal_process="codex"))
    assert (t.model, t.surface_tag) == ("GPT-6 Astra", "codex")


def test_aliases_and_file_selection(tmp_path):
    import json

    from bitfluent import guidance

    def passage(text, attrs=""):
        return f'<passage page="P" source="u"{attrs}>\n{text}\n</passage>'

    files = {
        "rewrite/openai/general.md": passage("general"),
        "rewrite/openai/models/gpt-6.2-sol.md": passage("sol"),
        "rewrite/openai/environments/codex.md": passage("codex, any model")
        + "\n\n"
        + passage("codex, astra", ' models="gpt-6.2-astra"'),
    }
    for key, text in files.items():
        path = tmp_path / "views" / key
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(f"# title\n\n{text}\n")
    (tmp_path / "views" / "index.json").write_text(
        json.dumps(
            {
                "files": {key: {"parts": [key.split("/", 1)[1]]} for key in files},
                "aliases": {"gpt62sol": "gpt-6.2-sol"},
                "environments": {"codex": {"lab": "openai"}},
            }
        )
    )
    (tmp_path / "index.json").write_text(
        json.dumps({"pages": [], "aliases": {"chatgpt-latest": {"value": "gpt-6.2-sol"}}})
    )
    pack = guidance.Pack(tmp_path)
    t = guidance.apply_aliases(resolve(Surface(bundle_id="com.openai.codex"), "Latest"), pack)
    assert (t.model_key, t.model, t.surface_tag) == ("gpt-6.2-sol", "GPT-6.2 Sol", "chatgpt")
    assert guidance.assemble(t, pack).sources == [
        "views/rewrite/openai/general.md",
        "views/rewrite/openai/models/gpt-6.2-sol.md",
    ]
    codex = guidance.apply_aliases(
        resolve(Surface(bundle_id="com.openai.codex", app_mode="codex"), "GPT-6.2 Sol"), pack
    )
    found = guidance.assemble(codex, pack)
    assert found.sources[-1] == "views/rewrite/openai/environments/codex.md"
    assert "codex, any model" in found.text and "codex, astra" not in found.text and not found.gap
