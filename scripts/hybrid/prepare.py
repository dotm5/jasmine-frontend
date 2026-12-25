"""Prepare local inputs. Cached upstream sources are verified on each run."""

import os
import subprocess
import sys
from pathlib import Path

here = Path(__file__).resolve().parent
root = here.parents[1] / ".tmp"
models = root / "model-lab"
spatial = root / "spatial-lab"


def run(directory, script):
    directory.mkdir(parents=True, exist_ok=True)
    subprocess.run([sys.executable, here / script], cwd=directory, check=True)


run(models, "models.py")
run(spatial, "fetch.py")
run(spatial, "shaders.py")
host = "windows-x86_64" if sys.platform == "win32" else "linux-x86_64"
glslc = (
    Path(os.environ["ANDROID_NDK_HOME"])
    / "shader-tools"
    / host
    / ("glslc.exe" if os.name == "nt" else "glslc")
)
for name in ["sgedge", "sgedge_r8", "nis16", "nis16_r8",
             "sgedge_shared", "sgedge_shared_gray", "nis16_shared",
             "nis16_shared_gray", "replay_gray"]:
    subprocess.run(
        [glslc, "--target-env=vulkan1.1", "-O", name + ".comp", "-o", name + ".spv"],
        check=True,
        cwd=spatial,
    )
