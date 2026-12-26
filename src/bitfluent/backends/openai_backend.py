"""OpenAI via the Responses API (official `openai` SDK). Parameters checked 2026-11-14 against
developers.openai.com/api/reference/resources/responses/methods/create.md and the 3.51 SDK."""

import time

import openai

from .base import BackendError, Completion, retryable_status

CACHE_TTL = "30m"


class OpenAIBackend:
    def __init__(self, api_key: str):
        self.client = openai.OpenAI(api_key=api_key, max_retries=0)

    def complete(
        self,
        *,
        model: str,
        system: str,
        user: str,
        effort: str,
        cache_key: str,
        max_output_tokens: int = 16000,
        timeout: float = 90,
    ) -> Completion:
        # The system prompt goes in a developer message with an explicit cache breakpoint at its
        # end, so the guidance prefix is cached and the draft isn't (`instructions` can't hold a
        # breakpoint). Equivalent to `instructions=system` for the model.
        input_items = [
            {
                "role": "developer",
                "content": [{"type": "input_text", "text": system, "prompt_cache_breakpoint": {"mode": "explicit"}}],
            },
            {"role": "user", "content": user},
        ]
        start = time.monotonic()
        try:
            resp = self.client.with_options(timeout=timeout).responses.create(
                model=model,
                input=input_items,
                reasoning={"effort": effort},
                text={"verbosity": "medium"},
                store=False,
                prompt_cache_key=cache_key or None,
                prompt_cache_options={"mode": "explicit", "ttl": CACHE_TTL},
                max_output_tokens=max_output_tokens,
            )
        except openai.APIStatusError as exc:
            raise BackendError(f"OpenAI {exc.status_code}: {exc.message}", retryable_status(exc.status_code)) from exc
        except openai.APIConnectionError as exc:
            raise BackendError(f"OpenAI connection error: {exc}", retryable=True) from exc
        latency = int((time.monotonic() - start) * 1000)
        if resp.status == "incomplete":
            reason = getattr(resp.incomplete_details, "reason", "unknown")
            raise BackendError(f"OpenAI response incomplete ({reason})")
        u = resp.usage
        cached = u.input_tokens_details.cached_tokens or 0
        writes = getattr(u.input_tokens_details, "cache_write_tokens", 0) or 0
        usage = {
            "input_tokens": max(0, u.input_tokens - cached - writes),
            "cached_input_tokens": cached,
            "cache_write_tokens": writes,
            "output_tokens": u.output_tokens,
            "reasoning_tokens": u.output_tokens_details.reasoning_tokens or 0,
        }
        return Completion(
            text=resp.output_text or "",
            model=resp.model,
            latency_ms=latency,
            usage=usage,
            stop_reason=resp.status,
        )
