"""USD per 1M tokens: (input, cached input, output). The registry's price wins; this table fills its gaps."""

from . import registry

PRICES: dict[str, tuple[float, float, float]] = {
    "claude-haiku-5-5": (0.10, 0.01, 0.50),
    "claude-sonnet-5-5": (2.00, 0.10, 10.00),
    "claude-opus-5-5": (4.00, 0.20, 20.00),
    "claude-fable-5-2": (8.00, 0.20, 40.00),
    "gpt-6-luna": (0.10, 0.01, 0.50),
    "gpt-6.1-terra": (1.00, 0.05, 5.00),
    "gpt-6.1-sol": (2.00, 0.10, 10.00),
    "gpt-6-astra": (10.00, 1.00, 50.00),
    "gpt-6.3-astra": (8.00, 0.40, 40.00),
    "gemini-helium": (1.50, 0.075, 7.50),
    "gemini-4-hydrogen": (1.50, 0.075, 7.50),
    "gemini-4-argon": (4.00, 0.20, 20.00),
    "gemini-4-neon": (3.00, 0.15, 15.00),
    "gemini-4-carbon": (4.00, 0.20, 20.00),
}

# Cache writes as a multiple of input: Claude 1.25x (5m) or 2x (1h); OpenAI 1.25x (30m) or 2.5x (12h).
CACHE_WRITE_MULT = {"5m": 1.25, "1h": 2.0, "30m": 1.25, "12h": 2.5}


def cost(model: str, usage: dict, cache_ttl: str = "5m") -> float | None:
    price = registry.price(model) or PRICES.get(model)
    if price is None:
        return None
    inp, cached, out = price
    uncached = usage.get("input_tokens", 0)
    reads = usage.get("cached_input_tokens", 0)
    writes = usage.get("cache_write_tokens", 0)
    output = usage.get("output_tokens", 0)  # includes reasoning/thinking tokens
    total = uncached * inp + reads * cached + writes * inp * CACHE_WRITE_MULT.get(cache_ttl, 1.25) + output * out
    return round(total / 1_000_000, 6)
