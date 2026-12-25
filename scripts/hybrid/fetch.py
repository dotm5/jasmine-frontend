"""Fetch pinned shader sources, or verify the existing unmodified files."""

import hashlib
import urllib.request
from pathlib import Path

NIS = "NVIDIAGameWorks/NVIDIAImageScaling/35e13ba316c98eeecf16f37eae70ce88019911f6/"
SGSR = "SnapdragonGameStudios/snapdragon-gsr/d926f074bcb9d714e179f1ce0fcb9ee2eeb5074e/"
art = "Artoriuz/ArtCNN/0837e5326e710f49e2ab0a8d995da0708047442e/LICENSE"
cunny = "funnyplanter/CuNNy/906031bb00c15dd6a6bbbaa21c0eb0b724ca8437/LICENSE"
files = {
    art: "209f5de8d5b2199918f8d986f97afff2bc28509f",
    cunny: "0a041280bd00a9d068f503b8ee7ce35214bd24a1",
    NIS + "NIS/NIS_Config.h": "b8982217d7c4ad99a4725af54336d7a5b24de443",
    NIS + "NIS/NIS_Main.glsl": "257c62ef7a23666e6f62e7e66ab595b7cfbac7bc",
    NIS + "NIS/NIS_Scaler.h": "02f645c2c01b0235d340d25c6cfc913000f7cc1b",
    NIS + "licence.txt": "68a4742eaa8ba10ba4b25b809d92f45ae89b0055",
    SGSR
    + "sgsr/v1/include/glsl/sgsr1_shader_mobile_edge_direction.frag": "d2df6462c654865ea063820674c78a0324f3f42a",
    SGSR + "LICENSE": "d9d513c75858739e0446ded1e48ff6c4d932518f",
}
folder = Path("upstream")
folder.mkdir(exist_ok=True)
for path, blob in files.items():
    dst = folder / {art: "ArtCNN-LICENSE", cunny: "CuNNy-LICENSE"}.get(
        path, Path(path).name
    )
    if dst.exists():
        data = dst.read_bytes()
    else:
        with urllib.request.urlopen(
            "https://raw.githubusercontent.com/" + path, timeout=30
        ) as response:
            data = response.read()
    if hashlib.sha1(b"blob %d\0" % len(data) + data).hexdigest() != blob:
        raise RuntimeError("Unexpected content: " + path)
    if not dst.exists():
        dst.write_bytes(data)
print("Verified", len(files), "pinned upstream blobs.")
