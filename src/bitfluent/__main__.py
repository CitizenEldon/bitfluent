import sys

sys.dont_write_bytecode = True  # the embedded engine lives in a signed bundle

from .service import serve

serve()
