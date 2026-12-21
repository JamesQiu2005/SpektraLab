"""Check the cached negative through the shipping C ABI with product profiles."""
import argparse
import ctypes as C

import numpy as np

from spk_ctypes import Engine
from spk_test_paths import add_engine_arguments, engine_options


def check(engine):
    density = engine._lib.spk_negative_density
    scalar = C.c_double
    density.argtypes = [C.c_void_p, C.c_char_p, scalar, scalar, scalar, scalar,
                        C.c_uint32, C.POINTER(scalar), C.POINTER(scalar)]
    density.restype = C.c_int32

    def measure(session, expected=0, tier=b"live", x=.25):
        a, b = scalar(99), scalar(99)
        rc = density(session._handle, tier, x, .5, .75, .5, 4, C.byref(a), C.byref(b))
        assert rc == expected, (rc, engine._last_error())
        if rc:
            assert a.value == b.value == 0
        return a.value, b.value

    rgb = np.empty((240, 360, 3), dtype=np.float32)
    rgb[:, :180] = .035
    rgb[:, 180:] = .32
    settings = dict(film_stock="kodak_tri_x_400", print_stock="ilford_multigrade_iv_rc",
                    grain_active=False, auto_exposure=False, glare_active=False)
    with engine.open(rgb, settings) as session:
        measure(session, -2)
        first, _ = session.render()
        before = measure(session)
        assert before[1] > before[0]
        measure(session, -1, x=float("nan"))
        measure(session, -1, tier=b"missing")
        measure(session, -2, tier=b"preview")
        session.set_params(dict(print_exposure=2.0))
        assert measure(session) == before
        changed, _ = session.render(reprint=True)
        assert not np.array_equal(first, changed)
        assert measure(session) == before
        session.set_params(dict(print_stock="fujifilm_crystal_archive_typeii"))
        session.render(reprint=True)
        assert measure(session) == before
        session.set_params(dict(exposure_compensation_ev=1.0))
        measure(session, -2)
        session.render()
        after = measure(session)
        assert after[0] > before[0] and after[1] > before[1]
        print("Tri-X density before and after +1 EV", before, after)
    with engine.open(rgb, dict(film_stock="kodak_portra_400")) as session:
        measure(session, -4)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    add_engine_arguments(parser)
    with Engine(**engine_options(parser.parse_args())) as engine:
        check(engine)
