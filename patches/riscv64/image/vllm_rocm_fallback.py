import glob
import pathlib
import sysconfig

# Resolve against the interpreter running this script: inside the image that is
# /opt/venv-torch, locally it is work/venv-stack.
_site = pathlib.Path(sysconfig.get_paths()["purelib"])
cands = glob.glob(str(_site / "vllm/platforms/__init__.py"))
assert cands, f"vllm platforms __init__ not found under {_site}"
p = cands[0]
s = open(p).read()

anchor = '    return "vllm.platforms.rocm.RocmPlatform" if is_rocm else None'
fallback = (
    "    # vllm-rocm-fallback: amdsmi is blind on this platform (PCI domain != 0000);\n"
    "    # fall back to PyTorch-based ROCm detection when amdsmi found nothing\n"
    "    if not is_rocm:\n"
    "        try:\n"
    '            import torch as _t\n'
    '            if getattr(_t.version, "hip", None) is not None and _t.cuda.is_available():\n'
    "                is_rocm = True\n"
    '                logger.debug("Confirmed ROCm platform via torch fallback.")\n'
    "        except Exception:\n"
    "            pass\n"
)

if "vllm-rocm-fallback" in s:
    print("VLLM_ROCM_FALLBACK_ALREADY")
else:
    assert anchor in s, "rocm_platform_plugin return anchor not found"
    s = s.replace(anchor, fallback + anchor, 1)
    open(p, "w").write(s)
    print("VLLM_ROCM_FALLBACK_PATCHED", p)
