"""bitfluent: rewrite a dictated prompt for the model it's going to."""

from importlib.metadata import version

__version__ = version("bitfluent")


def main() -> None:
    from .cli import main as cli_main

    cli_main()
