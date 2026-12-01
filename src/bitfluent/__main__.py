import sys

sys.dont_write_bytecode = True  # the embedded engine lives in a signed bundle

from . import main  # noqa: E402

main()
