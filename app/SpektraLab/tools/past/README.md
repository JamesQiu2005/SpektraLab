# Sources of past versions, for the tests that hold today's app to them

A library an older SpektraLab wrote must open in this one, and the other way round. The tests that hold this compile the
older code itself, never a second copy of its rules. These files are that code, byte for byte as the commit had it. They
used to be read with `git show`, which works only in a clone that has those commits, and the public repository's history
begins after most of them (2026-12-22).

| folder | what it is | read by |
|---|---|---|
| `88685135` | release 2.3.2 | `found_mask_selftest.sh`, `variant_keep_old.sh` |
| `99a82477` | release 2.3.1 | `layers_keep_check.sh` |
| `ba05fe00` | the tree before mask layers | `layers_keep_check.sh` |
| `8e5ce17b` | release 2.4.0 | `watermark_base_selftest.sh` |
| `6ad18046` | release 2.4.2 | `repair_seam_selftest.sh` |
| `97e27876` | the tree before Grain Softness | `grain_softness_selftest.sh` |

Never edit them: a test that needs another version gets a folder of its own.
