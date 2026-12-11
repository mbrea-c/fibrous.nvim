"""Optional CPU kernels. The NumPy renderer also supports source-only installs."""
import ctypes as C
import os
import numpy as np

library = None
path = os.environ.get("FIBROUS_PAPER_KERNELS")
if path:
    candidate = C.CDLL(path)
    if hasattr(candidate, "spread_pigment") and hasattr(candidate, "print_coverage"):
        library = candidate
        size = C.c_size_t
        byte = np.ctypeslib.ndpointer(dtype=np.uint8, flags="C_CONTIGUOUS")
        floats = np.ctypeslib.ndpointer(dtype=np.float32, flags="C_CONTIGUOUS")
        library.spread_pigment.argtypes = [size, size, byte, byte, byte, size, C.c_uint8, byte]
        library.print_coverage.argtypes = [size, floats, byte, C.c_void_p, C.c_float,
                                          C.c_void_p, byte]
        if hasattr(library, "deposit_dots"):
            indices = np.ctypeslib.ndpointer(dtype=np.int32, flags="C_CONTIGUOUS")
            weights = np.ctypeslib.ndpointer(dtype=np.uint16, flags="C_CONTIGUOUS")
            library.deposit_dots.argtypes = [size, size, byte, size, size, indices, weights,
                                             size, size, indices, weights, byte]
            library.deposit_dots.restype = None
        library.spread_pigment.restype = library.print_coverage.restype = None


def deposit(doses, ix, wx, iy, wy):
    h, w = doses.shape[:2]
    result = np.empty((len(iy), len(ix), 3), dtype=np.uint8)
    library.deposit_dots(w, h, doses, *ix.shape, ix, wx, *iy.shape, iy, wy, result)
    return result


def spread(dry, paths, edge, steps, decay):
    h, w = paths.shape
    result = np.empty_like(dry)
    library.spread_pigment(w, h, dry, paths, edge, steps, decay, result)
    return result


def composite(paper, dry, spread, strength, pickup):
    def ptr(a):
        return a.ctypes.data if a is not None else None
    result = np.empty_like(dry)
    library.print_coverage(dry.shape[0] * dry.shape[1], paper, dry, ptr(spread),
                          strength, ptr(pickup), result)
    return result
