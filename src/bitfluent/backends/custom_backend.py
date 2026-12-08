"""Any OpenAI-compatible Chat Completions endpoint the user adds in the app (Settings › API Keys)."""

import time
from typing import Any

import openai

from .base import BackendError, Completion, retryable_status


class CustomBackend:
    provider = "custom"

    def __init__(self, api_key: str, base_url: str):
        self.client = openai.OpenAI(api_key=api_key or "none", base_url=base_url, max_retries=0)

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
    ) -> Completion:
        start = time.monotonic()
        try:
            # No output limit: servers disagree on max_tokens vs max_completion_tokens, and rewrites are short.
            resp = self.client.with_options(timeout=timeout).chat.completions.create(
                model=model,
                messages=[{"role": "system", "content": system}, {"role": "user", "content": user}],
            )
        except openai.APIStatusError as exc:
            raise BackendError(f"{model} {exc.status_code}: {exc.message}", retryable_status(exc.status_code)) from exc
        except openai.APIConnectionError as exc:
            raise BackendError(f"{model} connection error: {exc}", retryable=True) from exc
        u = resp.usage
        usage = {
            "input_tokens": getattr(u, "prompt_tokens", 0) or 0,
            "cached_input_tokens": 0,
            "cache_write_tokens": 0,
            "output_tokens": getattr(u, "completion_tokens", 0) or 0,
            "reasoning_tokens": 0,
        }
        return Completion(
            text=resp.choices[0].message.content or "",
            model=resp.model or model,
            latency_ms=int((time.monotonic() - start) * 1000),
            usage=usage,
            stop_reason=resp.choices[0].finish_reason,
            request_id=getattr(resp, "id", None),
        )
