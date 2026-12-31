# Multi-dimension builds: arch / builder distro / image OS / baseline

`rvocs-hcs-amd` supports several **orthogonal** build dimensions in one branch:

| dimension | meaning | profile file |
| --- | --- | --- |
| `arch` | target architecture | `config/arch/<id>.sh` |
| `builder` (distro) | userland that runs `fetch → workdir → build → wheels` | `config/distro/<id>.sh` |
| `image_os` | runtime base image (`FROM`) | `config/image/<id>.sh` (policy: Ubuntu bases only — `ubuntu:26.04` riscv64 / `ubuntu:24.04` x86_64,aarch64) |
| `baseline` | software version set (upstream pins + framework versions + patch tree) | `config/baseline/<id>.sh` |
| `gpu_target` | GPU model / family | `config/gpu-targets.sh` |
| `mode` | `source` / `prebuilt`, `pip` / `source` wheels, image kind, components | CLI / profile enums |

Build identity has two selectable pieces (two-segment selection):

* **platform** (`--combo`): `(arch, builder, image_os)` declared in `config/combos.sh`,
  together with the **supported baselines** this builder has been adapted to
  (comma-separated baseline ids; not every builder is adapted to every baseline);
* **baseline** (`--baseline`): software version set declared in
  `config/baseline/<id>.sh`; the id embeds all patch-affecting versions:
  `<therock-tag>-torch<X.Y>-triton<X.Y>-vllm<X.Y>`
  (current: `therock-10.0-torch2.12-triton3.8-vllm0.27`). A baseline can also
  restrict supported architectures via `arches=` in its profile.

A **buildable combination** shown by `--list-combos` is `platform × supported
baseline` (one row per platform, with its `SUPPORTED_BASELINES` column; filtered
by `--baseline`). There are no combination-specific directories, branches or
`if distro=...` branches in stage scripts: differences live in profile keys or
the baseline+arch patch tree.

Platform ids use dot-separated dimensions and never omit a dimension:
`<arch>.<builder>.<image_os>` (e.g. `riscv64.fedora-45.ubuntu-26.04`). The legacy
dash ids (`riscv64-fedora-45` etc.) are accepted as deprecated aliases.

## Quick commands

```bash
./scripts/build.sh --list-baselines                    # software baselines + version matrix
./scripts/build.sh --list-combos                       # platform x baseline matrix + usage
./scripts/build.sh --list-combos --baseline <id>       # filter to one baseline
./scripts/build.sh --show-plan                         # what this host builds (host distro auto-detected)
./scripts/build.sh --show-plan --combo riscv64.fedora-45.ubuntu-26.04
./scripts/build.sh --show-plan --baseline therock-10.0-torch2.12-triton3.8-vllm0.27
./scripts/build.sh --show-plan --print image-tag       # machine-readable field
./scripts/build.sh --show-plan --print plan-fp
./scripts/build.sh --describe --format json            # capability contract for rvocs-main

./scripts/build.sh --distro fedora-45                  # explicit builder override (Ubuntu image base)
./scripts/build.sh --combo riscv64.fedora-45.ubuntu-26.04 \
  --baseline therock-10.0-torch2.12-triton3.8-vllm0.27 --gpu r9700
```

Precedence: CLI option > environment (`DISTRO`, `IMAGE_OS`, `BASELINE`, `COMBO`)
> combo declaration / host `/etc/os-release` > profile defaults.
`--combo` conflicts with an explicit `--arch`/`--distro`/`--image-os` are rejected.

## Host OS vs build environment vs image base

Three different things:

* **physical host OS**: only needs Docker + kernel/driver + GPU device nodes;
* **build environment (`builder`)**: provides the toolchain/glibc/Python actually
  used for compilation (`config/distro/<id>.sh`); when `--distro` is omitted the
  host distro is auto-detected from `/etc/os-release` (e.g. Fedora 45 riscv64 →
  `fedora-45`); `--distro` is an explicit override (e.g. for builder containers);
* **runtime image base (`image_os`)**: what the produced image `FROM`s
  (`config/image/<id>.sh`). **Image-base policy: all images use Ubuntu bases**
  (`ubuntu:26.04` on riscv64, `ubuntu:24.04` on x86_64/aarch64); Fedora/other
  distros are supported as **build environments only**, never as an image base.

When the host matches the `builder` profile, stages `fetch/workdir/build/wheels`
run **natively**. Otherwise they run inside the profile's `builder_image`
container (`docker run`, same architecture, no QEMU); `image`/`verify` always run
on the host. ABI rule: product dependencies must be a subset of what the image
base provides; the default reference pairing is `builder == image_os`.

## First new OS: Fedora 45 (from the `fedora/v0.1.0` kit)

`config/distro/fedora-45.sh` records the validated Fedora 45 facts:

| key | value | why |
| --- | --- | --- |
| `python` / `system_python` | `/usr/bin/python3.14` | Fedora's default python3 is 3.15; wheelhouse and image use cp314 |
| `llvm_cc` / `llvm_cxx` | `/usr/bin/gcc-15` / `/usr/bin/g++-15` | GCC 16 miscompiles the LLVM 23 optimizer |
| `pip_cc` / `pip_cxx` / `pip_cxxflags` | `gcc-15` / `g++-15` / `-Wno-array-bounds` | GCC 16 false-positive in xgrammar |
| `triton_build_proton` | `OFF` | validated reference build does not build proton |
| `image_venv_relink` | `1` | Ubuntu 26.04 image needs venv symlinks/pyvenv.cfg repointed to its python 3.14 |
| `image_libedit_compat` | `1` | Fedora-built libLLVM needs `libedit.so.0 -> libedit.so.2` |
| `builder_image` | `registry.fedoraproject.org/fedora:45` | used only when the host is not Fedora 45 |

Declared platforms (see `config/combos.sh`):

| platform (`--combo`) | arch | builder | image_os | supported baselines |
| --- | --- | --- | --- | --- |
| `riscv64.ubuntu-26.04.ubuntu-26.04` | riscv64 | ubuntu-26.04 | ubuntu-26.04 | `therock-10.0-torch2.12-triton3.8-vllm0.27` (reference) |
| `riscv64.fedora-45.ubuntu-26.04` | riscv64 | fedora-45 | ubuntu-26.04 | `therock-10.0-torch2.12-triton3.8-vllm0.27` (validated kit `fedora45-v0.1.0`) |

x86_64 is **not** a build platform (no x86 build combo is listed; the x86
prebuilt download/retag path is internal only). Fedora 45 is a **builder-only**
OS: there is no Fedora image-base profile or platform (all runtime images stay
Ubuntu).

So on a Fedora 45 riscv64 host plain `./scripts/build.sh` auto-detects the host
distro and resolves to `riscv64.fedora-45.ubuntu-26.04` (native build); on an
Ubuntu 26.04 host `./scripts/build.sh --distro fedora-45` resolves to the same
platform/plan and runs stages 01–04 in the Fedora builder container, producing
the same image tag and the same `plan-fp`.

`--list-combos` prints one row per declared build platform with columns
`ARCH / BUILDER / IMAGE_OS / COMBO / SUPPORTED_BASELINES`; the usage hint
(`--combo <platform> --baseline <baseline>`) is printed once in the footer
instead of repeating per row. Only baselines listed in the platform's
`supported_baselines` (and allowed by the baseline's `arches=`) are shown;
`--baseline <id>` filters the table to platforms supporting that baseline.
`plan_resolve` rejects a combo/baseline pair that is not declared compatible.

## Baselines and patch trees

A new software version combination gets a **new immutable baseline id** and its
own patch tree; existing baselines are never edited in place:

```
config/baseline/therock-10.0-torch2.12-triton3.8-vllm0.27.sh
patches/therock-10.0-torch2.12-triton3.8-vllm0.27/riscv64/
  ├── components.map
  ├── <component>/series + *.patch
  └── image/*.py
```

Key baseline profile fields: `therock_ref/therock_pin`, `rocm_version`,
`torch_version/triton_version/vllm_version`, `arches`, `patch_dir`
(optional explicit override), `description`. Platform-baseline compatibility is
declared in `config/combos.sh` via the `supported_baselines` argument of
`combo_declare` (comma-separated ids or `all`). `patch_root()` resolves
`patches/<baseline-id>/<arch>`; there is no legacy `patches/<arch>` fallback.
A new baseline is created by copying the previous baseline directory, rebasing
its patches, and adding a new `config/baseline/<id>.sh`.

Image tags (generated by `plan_resolve`, never by hand):

```
rvocs-vllm-therock-r9700-riscv64:v0.2.3                    # reference platform + default baseline
rvocs-vllm-therock-r9700-riscv64:v0.2.3.h-fedora-45        # Fedora build host -> Ubuntu 26.04 image
rvocs-vllm-therock-r9700-riscv64:v0.2.3.b-<baseline-id>    # non-default baseline
```

Qualifier order: `.b-<baseline>` `.h-<builder>` `.i-<image-os>` (`.i-` is
reserved for a future non-reference image base; under the Ubuntu-only image
policy it is normally absent). The reference platform+default baseline keeps
the plain tag; non-reference source builds use `work/<platform>[-b-<baseline>]/`
(reference uses `work/`). Images carry `org.rvocs.*` OCI labels (arch, baseline,
combo/platform, distro-buildhost, image-os, gpu, plan-fp, upstream.rocm,
version).

## Plan identity and caching

`plan_resolve` freezes product-affecting inputs into `work/.../plan.env`;
`plan-fp` is its sha256 prefix (16 hex). `stage_key_of` combines plan-fp with the
stage content fingerprint; `scripts/03-build.sh` and `ci/stage.sh` call the same
implementation. Execution knobs (`--jobs`, `--workdir`, `--proxy`) are NOT part
of the plan. The TheRock build directory records its owning plan
(`build/.rvocs-plan`) and refuses to be reused by a different plan (run
`scripts/tools/baseline.sh clean --yes` to clear it).

## Adding a value / dimension

| to add | change |
| --- | --- |
| new build-host OS | `config/distro/<id>.sh` + `config/combos.sh` platform line + `distro_pkg` map; no script edits |
| new runtime base image | `config/image/<id>.sh` + `docker/distro/<id>.install` fragment + platform combo (must stay Ubuntu under current policy; cross-distro base needs ABI validation) |
| new architecture | `config/arch/<id>.sh` + platform combos + CI runner labels |
| new software version set | `config/baseline/<id>.sh` + `patches/<id>/<arch>/` tree (copy previous tree, rebase patches) |
| new GPU | one `gpu_define` line in `config/gpu-targets.sh` |

Contract self-test: `bash ci/plan-selftest.sh` (no docker/GPU required, uses
`RVOCS_OS_RELEASE` to simulate hosts).
