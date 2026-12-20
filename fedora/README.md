# Fedora 45 host build kit (`fedora45-v0.1.0`)

This branch/tag provides a **reproducible Fedora 45 riscv64 host build recipe** for the
`rvocs-hcs-amd` Ubuntu 26.04 container image, plus a prebuilt Python wheelhouse.
The host OS is Fedora 45; the final image base is `ubuntu:26.04` (the build host is
not the runtime image OS).

The kit is intentionally decoupled from the repository's Ubuntu CI/image version:
- branch: `fedora/v0.1.0`
- tag: `fedora45-v0.1.0`
- independent kit version: `fedora/VERSION` (`v0.1.0`)
- the repository root `VERSION` is not changed
- `.github/workflows/build.yml` only triggers on `v*` / `RVOCs-*` tags, so
  `fedora45-v*` does not start the Ubuntu image build
- the default image tag here is `rvocs-vllm-therock10.0-r9700-riscv64:fedora45-v0.1.0`

## What is in the release

Only two large release assets are published for a kit version:

1. `rvocs-fedora45-v0.1.0-recipe.tar.gz`
   - the repository recipe at tag `fedora45-v0.1.0` (scripts, patches, Dockerfile, this kit)
   - `.git-bundle/repo.bundle` so the extracted recipe is self-contained
2. `rvocs-fedora45-v0.1.0-wheelhouse-cp314-riscv64.tar.zst`
   - prebuilt cp314 riscv64 wheels for `torch`, `torchvision`, `triton`, `vllm`
   - SHA-256 is pinned in [`wheelhouse.sha256`](wheelhouse.sha256)

Everything else is built from source on the Fedora 45 host: TheRock/ROCm,
Python runtime dependencies, and the final Docker image.

## Prerequisites (validated host)

- Fedora Linux 45, `riscv64`
- Python 3.14 at `/usr/bin/python3.14` (device `python3.14`)
- Docker (current user can run `docker`, or run as root)
- `gcc-15`/`g++-15` present (the branch scripts use them for amd-llvm and xgrammar)
- enough disk for TheRock sources/build and a large swap if needed (the validated
  build host used a multi-hundred-GB workspace and swap)
- network access to GitHub and the Python package indexes

## Quick start

Download both assets from the GitHub Release into one directory, then:

```bash
tar -xzf rvocs-fedora45-v0.1.0-recipe.tar.gz
cd rvocs-fedora45-v0.1.0

# The recipe archive bootstraps its own Git metadata from .git-bundle/repo.bundle.
./fedora/build-fedora.sh \
  --wheelhouse ../rvocs-fedora45-v0.1.0-wheelhouse-cp314-riscv64.tar.zst
```

Alternatively, clone the tag directly and download only the wheelhouse:

```bash
git clone --branch fedora45-v0.1.0 --depth 1 \
  https://github.com/RVOCs-org/rvocs-hcs-amd.git
cd rvocs-hcs-amd
./fedora/build-fedora.sh \
  --wheelhouse /path/to/rvocs-fedora45-v0.1.0-wheelhouse-cp314-riscv64.tar.zst
```

Default output image:

```text
rvocs-vllm-therock10.0-r9700-riscv64:fedora45-v0.1.0
```

Pass `--tag <image:tag>` to override.

## Build stages / resume

The wrapper runs these stages in order for `--stage all`:

| stage | what it does |
|---|---|
| `preflight` | host/toolchain/disk/memory preflight via `scripts/build.sh` |
| `prep` | fetch TheRock + framework sources and apply patches (`fetch` + `workdir`) |
| `build` | build TheRock/ROCm from source |
| `wheels` | install the prebuilt wheelhouse, Python runtime deps, and venv |
| `image` | assemble build context and build the Docker image |
| `verify` | in-container smoke checks |

The long build can be resumed stage by stage:

```bash
./fedora/build-fedora.sh --stage prep
./fedora/build-fedora.sh --stage build --jobs 24
./fedora/build-fedora.sh --stage wheels \
  --wheelhouse ../rvocs-fedora45-v0.1.0-wheelhouse-cp314-riscv64.tar.zst
./fedora/build-fedora.sh --stage image
GPU_RUN=1 ./fedora/build-fedora.sh --stage verify
```

Useful options: `--workdir DIR`, `--proxy auto|cn|direct`, `--jobs N`,
`--base-image IMAGE`, `--tag IMAGE:TAG`, `--dry-run`, `--help`.

## What the script fixes on Fedora 45

The branch recipe includes the Fedora 45 fixes validated on the reference host:

- pin build-side Python to `/usr/bin/python3.14` (Fedora 45's default `python3`
  is 3.15, while the wheelhouse and final Ubuntu 26.04 image use Python 3.14)
- in the Dockerfile: fix `pyvenv.cfg`, venv Python symlinks, and `libedit.so.0`
  compatibility for Ubuntu 26.04
- force GCC 15/`g++-15` for amd-llvm (host GCC 16 miscompiles the LLVM 23
  optimizer) and for the xgrammar source build
- keep the gfx1201-only / memory-clamp behavior from the validated build

Version and checksum pins are recorded in [`versions.lock.json`](versions.lock.json)
and [`wheelhouse.sha256`](wheelhouse.sha256).

## Maintainer release packaging

`fedora/package-release.sh` recreates both release assets from a tagged checkout
and optionally uploads them with `gh`:

```bash
./fedora/package-release.sh --out-dir /tmp/rvocs-f45-release
# or, with GitHub CLI authenticated:
./fedora/package-release.sh --upload
```

See the script's `--help` for options.
