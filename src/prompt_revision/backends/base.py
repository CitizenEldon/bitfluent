"""Common shape for the three lab backends."""

from dataclasses import dataclass, field
from typing import Any, Protocol


@dataclass
class Completion:
    text: str
    model: str  # model that served the request (may differ after a refusal fallback)
    latency_ms: int
    usage: dict[str, int] = field(default_factory=dict)
    # usage keys: input_tokens (uncached), cached_input_tokens, cache_write_tokens,
    # output_tokens (incl. reasoning), reasoning_tokens
    stop_reason: str | None = None
    request_id: str | None = None


class BackendError(Exception):
    pass


class Backend(Protocol):
    provider: str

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
    ) -> Completion: ...
