"""Gemini via the Interactions API (official `google-genai` SDK). Parameters checked 2026-11-14
against aistudio.google.com/api-reference/interactions-api/create-interaction.md and SDK 3.3."""

import time
from typing import Any

from google import genai

from .base import BackendError, Completion


class GeminiBackend:
    provider = "google"

    def __init__(self, api_key: str):
        self.client = genai.Client(api_key=api_key)

    def complete(
        self,
        *,
        model: str,
        system: str,
        user: str,
        effort: str,
        cache_key: str,
        max_output_tokens: int = 32768,
        json_schema: dict[str, Any] | None = None,
        timeout: float = 90,
    ) -> Completion:
        # Gemini 4 has implicit caching only (no explicit cache in Interactions). Google
        # recommends a high cap (Neon: 65536) because thinking counts against it.
        kwargs: dict[str, Any] = dict(
            model=model,
            system_instruction=system,
            input=user,
            store=False,  # interactions are stored by default (1 day free tier, 55 days paid)
            generation_config={"thinking_level": effort, "max_output_tokens": max(max_output_tokens, 32768)},
        )
        if json_schema is not None:
            kwargs["response_format"] = {"type": "text", "mime_type": "application/json", "schema": json_schema}
        start = time.monotonic()
        try:
            it = self.client.interactions.create(timeout=timeout, **kwargs)
        except Exception as exc:  # google-genai raises several error types; report them uniformly
            raise BackendError(f"Gemini error: {exc}") from exc
        latency = int((time.monotonic() - start) * 1000)
        u = it.usage
        total_in = getattr(u, "total_input_tokens", 0) or 0
        cached = getattr(u, "total_cached_tokens", 0) or 0
        thought = getattr(u, "total_thought_tokens", 0) or 0
        usage = {
            "input_tokens": max(0, total_in - cached),
            "cached_input_tokens": cached,
            "cache_write_tokens": 0,
            "output_tokens": (getattr(u, "total_output_tokens", 0) or 0) + thought,
            "reasoning_tokens": thought,
        }
        return Completion(
            text=it.output_text or "",
            model=getattr(it, "model", model) or model,
            latency_ms=latency,
            usage=usage,
            stop_reason=getattr(it, "status", None),
        )
