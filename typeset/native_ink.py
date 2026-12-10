"""Optional CPU kernels. The NumPy renderer also supports source-only installs."""
import ctypes as C
import os
import numpy as np

library = None
path = os.environ.get("FIBROUS_PAPER_KERNELS")
if path:
    library = C.CDLL(path)
    size = C.c_size_t
    def array(dtype):
        return np.ctypeslib.ndpointer(dtype=dtype, flags="C_CONTIGUOUS")
    library.mix_ink.argtypes = [size, size, array(np.float32), array(np.uint8),
                                array(np.float32), array(np.float32), size, C.c_float, array(np.uint8)]
    library.composite.argtypes = [size, array(np.float32), array(np.uint32), array(np.uint32),
                                  C.c_void_p, C.c_double, array(np.uint8)]
    library.mix_ink.restype = library.composite.restype = None

def mix(coverage, paths, fine, coarse, steps, decay):
    h, w = coverage.shape
    result = np.empty((h, w, 4), dtype=np.uint8)
    library.mix_ink(w, h, coverage, paths, fine, coarse, steps, decay, result)
    return result

def composite(paper, black, light, ink, strength):
    result = np.empty(paper.shape, dtype=np.uint8)
    library.composite(black.size, paper, black, light, ink.ctypes.data if ink is not None else None,
                      strength, result)
    return result
