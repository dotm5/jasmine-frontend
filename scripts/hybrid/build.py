"""Build the Snapdragon hybrid library with verified weights and shaders."""

import hashlib
import os
import shutil
import subprocess
import sys
from pathlib import Path

base = Path(__file__).resolve().parents[2]
tmp = base / ".tmp"
sdk = Path(os.environ["ANDROID_NDK_HOME"])
bin = (
    sdk
    / "toolchains/llvm/prebuilt"
    / ("windows-x86_64" if os.name == "nt" else "linux-x86_64")
    / "bin"
)
work = tmp / "hybrid"
work.mkdir(exist_ok=True)
deps = tmp / "snapdragon"
lib = deps / "jniLibs/arm64-v8a"
spatial = tmp / "spatial-lab"
subprocess.run(
    [sys.executable, Path(__file__).with_name("fetch.py")], cwd=spatial, check=True
)


def embed(filename, names):
    contents = []
    for name, (path, digest) in names.items():
        b = (tmp / path).read_bytes()
        if hashlib.sha256(b).hexdigest() != digest:
            raise RuntimeError(f"Unexpected asset {path}")
        contents.append(
            "alignas(16) static const unsigned char "
            + name
            + "[] = {"
            + ",".join(map(str, b))
            + "};\n"
        )
    (work / filename).write_text(
        "".join(contents).replace("alignas(16)", "__attribute__((aligned(16)))")
    )


embed(
    "weights.inc",
    {
        "nv24": (
            "model-lab/nv24_256.tflite",
            "81ec8bbbef60f09f267e434d03151ba630e2c0214d71861a4c5df846f29f4234",
        ),
        "ds": (
            "model-lab/C4F16_DS_256.tflite",
            "8006c526e95840943dfb140f727f944c6e34927cf2e0ffc28f38405103ce0197",
        ),
    },
)
embed(
    "shaders.inc",
    {
        k: ("spatial-lab/" + k + ".spv", v)
        for k, v in {
            "sgedge_shared": "bd874e9f59f5a6189616efa9e7f577fcc7b397c66aba245b4e23451e3d61ad92",
            "sgedge_shared_gray": "fc9d8a0f17f37146a239aa12a088ce6e9a507051a499c51d9c586b57a67a5bf8",
            "nis16_shared": "8c583c7839f9086dacd51a7defca0dfcbbf45ee382f81054deb3167e19baa6bc",
            "nis16_shared_gray": "9524511bbda452c4e3672be70aceb07808038bc0134cb024bccc7b2f5d281581",
            "replay_gray": "375435d4395b39096099e4e34298e4f9e9a6b5b764c11c49074dbca08dccbf02",
            "nis16": "8e8d16b788b5379daf83d7023c0cc565ac37aea4e4f1f711b81378ba7873a2c9",
            "nis16_r8": "19a6a2dc7db758163f58eba148537016a5c1613b613b5b39beca3e877f089268",
            "sgedge": "2869e979e1456a5ff7455ddfe1ee16399e0fc9111697ab4ae5148bd1a0ff871d",
            "sgedge_r8": "1af903d85bee3f13b4a988d789c2cf1b37bfe680e3cc4bc85a7a41be2ffe6240",
        }.items()
    },
)
opts = [
    "--target=aarch64-linux-android26",
    "-fPIC",
    "-O3",
    "-fvisibility=hidden",
    "-iquote",
    str(work),
    "-I" + str(deps),
    "-I" + str(tmp / "spatial-lab/upstream"),
    "-DJASMINE_HYBRID",
    "-ffunction-sections",
    "-fdata-sections",
]
exe = ".exe" if os.name == "nt" else ""
subprocess.run(
    [bin / ("clang" + exe), *opts, "-c", base / "scripts/htp.c", "-o", work / "npu.o"],
    check=True,
)
subprocess.run(
    [
        bin / ("clang++" + exe),
        *opts,
        "-std=c++17",
        "-shared",
        "-static-libstdc++",
        "-Wl,-z,max-page-size=16384",
        "-Wl,-z,defs",
        "-Wl,--gc-sections",
        "-Wl,--exclude-libs,ALL",
        "-s",
        base / "scripts/hybrid/hybrid.cpp",
        work / "npu.o",
        "-L" + str(lib),
        "-lQnnTFLiteDelegate",
        "-ltensorflowlite_jni",
        "-ldl",
        "-lm",
        "-lvulkan",
        "-landroid",
        "-o",
        work / "libjasmine_sr.so",
    ],
    check=True,
)

# Only the hybrid Snapdragon source set includes this directory.
package = work / "package"
abi = package / "jniLibs/arm64-v8a"
licenses = package / "assets/licenses"
abi.mkdir(parents=True, exist_ok=True)
licenses.mkdir(parents=True, exist_ok=True)
for name, source in {
    "ArtCNN": "ArtCNN-LICENSE",
    "CuNNy": "CuNNy-LICENSE",
    "NIS": "licence.txt",
    "SGSR": "LICENSE",
}.items():
    shutil.copyfile(spatial / "upstream" / source, licenses / (name + "-LICENSE.txt"))
for name in ("GPL-3.0.txt", "HYBRID-NOTICE.txt"):
    shutil.copyfile(Path(__file__).with_name(name), licenses / name)
shutil.copyfile(work / "libjasmine_sr.so", abi / "libjasmine_sr.so")
