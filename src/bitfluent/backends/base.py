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
    """A failed call. `retryable` marks timeouts, dropped connections, rate limits and 5xx errors."""

    def __init__(self, message: str, retryable: bool = False):
        super().__init__(message)
        self.retryable = retryable


RETRYABLE_STATUS = {408, 409, 429}


def retryable_status(code: int | None) -> bool:
    return bool(code) and (code in RETRYABLE_STATUS or code >= 500)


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
