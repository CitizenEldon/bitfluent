"""bitfluent: rewrite a dictated prompt for the model it's going to."""

__version__ = "0.1.4"


def main() -> None:
    from .cli import main as cli_main

    cli_main()
