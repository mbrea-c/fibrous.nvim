"""Optional CPU kernels. The NumPy renderer also supports source-only installs."""
import ctypes as C
import os
import numpy as np

library = None
path = os.environ.get("FIBROUS_PAPER_KERNELS")
if path:
    candidate = C.CDLL(path)
    if hasattr(candidate, "spread_pigment") and hasattr(candidate, "print_pigment"):
        library = candidate
        size = C.c_size_t
        byte = np.ctypeslib.ndpointer(dtype=np.uint8, flags="C_CONTIGUOUS")
        floats = np.ctypeslib.ndpointer(dtype=np.float32, flags="C_CONTIGUOUS")
        library.spread_pigment.argtypes = [size, size, byte, byte, byte, size, C.c_uint8, byte]
        library.print_pigment.argtypes = [size, floats, byte, C.c_void_p, C.c_float,
                                          C.c_void_p, C.c_void_p, byte]
        library.spread_pigment.restype = library.print_pigment.restype = None


def spread(dry, paths, edge, steps, decay):
    h, w = paths.shape
    result = np.empty_like(dry)
    library.spread_pigment(w, h, dry, paths, edge, steps, decay, result)
    return result


def composite(paper, dry, spread, strength, pickup, moisture):
    def ptr(a):
        return a.ctypes.data if a is not None else None
    result = np.empty_like(dry)
    library.print_pigment(dry.shape[0] * dry.shape[1], paper, dry, ptr(spread),
                          strength, ptr(pickup), ptr(moisture), result)
    return result
