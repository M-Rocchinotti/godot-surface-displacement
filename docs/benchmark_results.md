# GADS benchmark results

GTX 1080, Vulkan 1.4.312, Godot 4.7.2, 1920 x 1080, V-Sync off. Measured 2026-12-07 on branch
`v1.1-integration`; "before" is a58989b (with the review fixes 048e34f..952faba, which touch no
measured path), "after" is the performance pass (f9c19ee..c50d565).

## Preset GPU cost (`python tools/run_benchmark.py`, `tests/benchmark.gd`)

3 x (150 warm-up + 300 sampled frames), median; "added" = viewport GPU time minus the same ground
with an ORMMaterial3D (normal mapping only). Both runs started on an idle GPU (utilisation at most
1 %, no other rendering engine; none started during the runs).

| Preset | features | before: added ms | after: added ms | target ms | after: spread |
|---|---|---|---|---|---|
| Off | all of the preset | 0.403 | 0.443 | - | 0.007 |
| Low | all of the preset | 0.811 | 0.839 | 0.5 | 0.294 |
| Medium | all of the preset | 1.888 | 1.894 | 1.2 | 0.412 |
| High | all of the preset | 2.343 | 2.139 | 2.0 | 0.489 |
| Ultra | all of the preset | **7.082** | **4.544** | 3.0 | 0.097 |
| Ultra | no scatter | 7.106 | 4.188 | - | 0.579 |
| Ultra | no near field | 1.960 | 1.645 | - | 0.116 |
| Ultra | no near field, no self shadow | 1.211 | 1.213 | - | 0.373 |
| Medium | + depth write | 2.282 | 2.340 | - | 0.616 |

Baseline (ORMMaterial3D): 1.414 ms before, 1.393 ms after. Budget check: 4 presets over budget,
before and after.

**Ultra's near field** lost 2.5 ms: since the per-texel control map (089d778) every
GADSDisplacementField3D marched with a runtime branch on it in each relief sample, bound or not. A
bisect of `tests/benchmark.gd` over 4d62dcb..952faba put the step there (Ultra about 5.0 before,
6.3-7.5 after it); the field variants now compile that path only where a control map is bound
(`gads_field_*_control`). A/B on the same build: 7.16 / 7.44 ms with the branch, 4.68 / 4.86 ms
without.

**Still over the targets.** At the rename commit (4d62dcb, measured the same day the same way:
Off 0.11, Low 0.50, Medium 1.10, High 1.48, Ultra 2.96 ms added) the presets were within their
targets, as the README's table of 2026-09-24 says. The rest of the increase came with the features
since then (field layers as texture arrays, surface paint, flow and pulse, displacement masks,
per-node variation, fade by size on screen, debug views, silhouette parallax): the per-commit
measurements of the bisect drift up within their run-to-run noise (0.1-0.5 ms) without another
single step. Bringing the presets back within budget needs those features moved behind variants
or presets; it is not done here.

## CPU and memory (`tests/perf_bench.gd`)

Median where repeated. `python tests/data/make_perf_fixtures.py` writes the 8k height maps first.

| Path | before | after |
|---|---|---|
| Hills demo: layer arrays (terrain material + its field) | 170.7 MB (8 arrays, 4 RGBA8 / RF slices of 1024^2) | 16.0 MB (4 shared arrays: DXT1, RGTC, DXT1, RH; 3 slices) |
| Hills demo: texture memory the scene adds | 314.1 MB | 159.4 MB |
| Hills demo: `GADSTerrain3D.rebuild()` | 2 440 ms | 177 ms |
| Hills demo: viewport GPU time (1080p) | 6.40 ms | 5.66 ms |
| 2049^2 terrain, 16 regions: sculpt dab (8 m) | 86.1 ms | 21.5 ms |
| ... its flush_edits() (now holds the collision update) | 6.8 ms | 21.3 ms |
| ... a stroke frame: 4 sculpt dabs + flush | 744 ms | 72 ms |
| ... splat dab / its flush | 117.3 / 36.5 ms | 21.5 / 35.7 ms |
| ... colour dab / its flush | 160.5 / 51.7 ms | 4.6 / 53.6 ms |
| ... paint_layer dab | 14.1 ms | 15.7 ms |
| Cliff demo: main-thread part of a view-dependent refresh | 11.4 ms | 1.7 ms |
| Hills field: `get_surface_height()` | 49.6 us | 34.5 us (thread-safe sampling; same checksum) |
| Hills field: `raycast_surface()`, 3.1 m | 76.3 ms | 47.1 ms |
| 8192^2 16-bit grey PNG (Paeth rows) import | 77.9 s | 7.8 s |
| 8192^2 R16 import | 3.5 s | 3.2 s (unchanged code) |
| Deformation field 1024^2 following a walker, per frame | 3.72 ms | 0.02 ms |
| ... a frame with a footprint stamped | 3.63 ms | 3.63 ms |

The two query rows are medians of three runs after ground sampling was made thread-safe (results
in locals, the float cache taken under a mutex). Reading the cache reference without the mutex
measured the same within noise (34.7 us, 47.6 ms) and is not safe: GDScript has no atomic
reference swap, so a sample copying the reference while another thread replaces it can take a
freed Array (it crashed under the logic tests' worker-thread check). The remaining cost is
GDScript arithmetic on 16 texels a sample.

Not changed: the flush after a splat or colour dab converts and uploads the whole map texture
(Godot 4.7 has no partial texture upload for scripts: an ImageTexture's RenderingDevice texture
has no copy-to usage), and the native items (crater spot binning, raw-pointer array access, native
validation; `docs/TODO_NATIVE_PLATFORMS.md`).
