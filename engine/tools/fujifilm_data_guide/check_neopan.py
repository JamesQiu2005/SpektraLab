"""Rebuild the four Neopan D-76 curves in memory against FUJIFILM AF3-207U.

Run python3 check_neopan.py ProfessionalFilmDataGuide.pdf (NumPy, SciPy, PyMuPDF).
Use the 2005 guide from https://asset.fujifilm.com/www/us/files/2020-03/3ab271f46f8d71c7e4c91bcedb7de050/ProfessionalFilmDataGuide.pdf
Add --spectral with spektrafilm v0.3.3 on PYTHONPATH to check absolute D55
grey exposure. Without it sensitivity is checked against the standard stock
only. Neither experimental time has independent step-wedge data.
"""
import argparse
import hashlib
import json
from pathlib import Path
from tempfile import TemporaryDirectory

import numpy as np
import pymupdf

import build_bw
import digitise_bw


GUIDE = "64c6455651b9f13f5cd190219e4928d1fdf13ecf33859c4691d830bced8d3d36"
PROFILES = Path(__file__).resolve().parents[2] / "resources_product" / "profiles"


def check(doc, iso, page, span, times, standard, variant, minutes, *, spectral=False):
    stock = f"fujifilm_neopan_{iso}"
    curves, _ = digitise_bw.read_chart(doc, {"page": page, "at": [120, 300]}, "char")
    family = digitise_bw.char_family(curves, len(times), span)
    base = json.loads((PROFILES / f"{stock}.json").read_text())["data"]
    sensitivity = np.asarray(base["log_sensitivity"])[:, 0]
    with TemporaryDirectory() as folder:
        raw = Path(folder)
        for time, curve in zip(times, family):
            np.savetxt(raw / f"density_curve_{time}.csv", curve["v"], delimiter=",", fmt="%.5f")
        for suffix, time in [("", standard), (variant, minutes)]:
            name = stock + suffix
            spec = {"iso": iso, "char": {"times": times, "use_time": time}, "dev_note": "D-76 at 20 C"}
            data, _, log = build_bw.development(raw, spec, sensitivity)
            profile = json.loads((PROFILES / f"{name}.json").read_text())
            if profile["info"]["stock"] != name:
                raise ValueError(f"wrong stock identifier in {name}")
            actual = profile["data"]
            for key in ("log_exposure", "wavelengths", "log_sensitivity", "channel_density"):
                np.testing.assert_array_equal(actual[key], data[key], err_msg=f"{name}: {key}")
            if spectral:
                # The standard and variant could share the same scale error.
                # Use the profile builder's D55 reference and tolerance.
                levels = [build_bw.grey_scale(channel) for channel in np.asarray(actual["log_sensitivity"]).T]
                np.testing.assert_allclose(levels, np.ones(3), rtol=0, atol=1e-9, equal_nan=False,
                                           err_msg=f"{name}: D55 grey exposure")
                print(name, "D55 grey exposure", levels)
            for key in ("density_curves", "base_density", "midscale_neutral_density"):
                np.testing.assert_allclose(actual[key], data[key], rtol=0, atol=1e-10, equal_nan=False,
                                           err_msg=f"{name}: {key}")
            # The fitted layer shares vary slightly with the SciPy solver.
            np.testing.assert_allclose(actual["density_curves_layers"], data["density_curves_layers"],
                                       rtol=0, atol=1e-4, equal_nan=False, err_msg=f"{name}: layers")
            fit = actual["density_curves_model"]
            if fit["model_type"] != "cdfs":
                raise ValueError(f"{name}: expected a CDF fit")
            for key in ("centers", "amplitudes", "sigmas"):
                np.testing.assert_allclose(fit[key], data["density_curves_model"][key],
                                           rtol=0, atol=1e-4, equal_nan=False, err_msg=f"{name}: {key}")
            print(name, json.dumps(log))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("guide", type=Path)
    parser.add_argument("--spectral", action="store_true",
                        help="verify D55 grey exposure with spektrafilm v0.3.3")
    args = parser.parse_args()
    pdf = args.guide.read_bytes()
    if hashlib.sha256(pdf).hexdigest() != GUIDE:
        parser.error("expected FUJIFILM AF3-207U (2005), PDF SHA-256 " + GUIDE)
    with pymupdf.open(stream=pdf, filetype="pdf") as doc:
        # EI 800, small tank at 20 C. Times on printed pp. 76 (135) and 78.
        # Curves on pp. 82 and 84. PDF indices are zero-based.
        check(doc, 400, 40, 4, [7.5, 8.75, 12], 7.5, "_push1", 8.75, spectral=args.spectral)
        check(doc, 1600, 41, 3.5, [4, 5.25, 7.5], 7.5, "_pull1", 5, spectral=args.spectral)


if __name__ == "__main__":
    main()
