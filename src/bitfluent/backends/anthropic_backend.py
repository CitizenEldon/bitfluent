"""Claude via the Messages API (official `anthropic` SDK)."""

import time
from typing import Any

import anthropic

from .base import BackendError, Completion, retryable_status

# Opus 5.5 and Sonnet 5.5 can decline on safety classifiers; let the API retry on its
# default fallback model inside the same call. Haiku 5.5 has no server-side fallback.
FALLBACK_MODELS = {"claude-opus-5-5", "claude-sonnet-5-5", "claude-fable-5-2"}
FALLBACK_BETA = "server-side-fallback-2026-07-01"


class AnthropicBackend:
    provider = "anthropic"

    def __init__(self, api_key: str, cache_ttl: str = "1h"):
        # Explicit key: never read from the environment.
        self.client = anthropic.Anthropic(api_key=api_key, max_retries=0)
        self.cache_ttl = cache_ttl

    def complete(
        self,
        *,
        model: str,
        system: str,
        user: str,
        effort: str,
        cache_key: str,
        max_output_tokens: int = 16000,
        json_schema: dict[str, Any] | None = None,
        timeout: float = 90,
        cache_ttl: str | None = None,  # per-request override of the configured TTL ("5m" or "1h")
    ) -> Completion:
        cache: dict[str, str] = {"type": "ephemeral"}
        if (cache_ttl or self.cache_ttl) == "1h":
            cache["ttl"] = "1h"
        output_config: dict[str, Any] = {"effort": effort}
        if json_schema is not None:
            output_config["format"] = {"type": "json_schema", "schema": json_schema}
        kwargs: dict[str, Any] = {
            "model": model,
            "max_tokens": max_output_tokens,
            "system": [{"type": "text", "text": system, "cache_control": cache}],
            "messages": [{"role": "user", "content": user}],
            "output_config": output_config,
        }
        client = self.client.with_options(timeout=timeout)
        start = time.monotonic()
        try:
            if model in FALLBACK_MODELS:
                resp = client.beta.messages.create(betas=[FALLBACK_BETA], fallbacks="default", **kwargs)
            else:
                resp = client.messages.create(**kwargs)
        except anthropic.APIStatusError as exc:
            raise BackendError(
                f"Anthropic {exc.status_code}: {exc.message}", retryable_status(exc.status_code)
            ) from exc
        except anthropic.APIConnectionError as exc:
            raise BackendError(f"Anthropic connection error: {exc}", retryable=True) from exc
        latency = int((time.monotonic() - start) * 1000)

        if resp.stop_reason == "refusal":
            raise BackendError("Claude declined to rewrite this text (refusal)")
        text = "".join(b.text for b in resp.content if b.type == "text")
        u = resp.usage
        usage = {
            "input_tokens": u.input_tokens or 0,
            "cached_input_tokens": u.cache_read_input_tokens or 0,
            "cache_write_tokens": u.cache_creation_input_tokens or 0,
            "output_tokens": u.output_tokens or 0,
        }
        return Completion(
            text=text,
            model=resp.model,
            latency_ms=latency,
            usage=usage,
            stop_reason=resp.stop_reason,
            request_id=getattr(resp, "_request_id", None),
        )
