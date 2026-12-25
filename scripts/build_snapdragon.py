"""Assemble just the SM8650 HTP V75 libraries and the native page delegate."""
from pathlib import Path
import hashlib
import os
import subprocess
import sys
import zipfile

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / ".tmp/snapdragon"
LIB = OUT / "jniLibs/arm64-v8a"
CACHE = ROOT / ".toolchains/downloads"
MAVEN = "https://repo.maven.apache.org/maven2/com/qualcomm/qti"
FILES = [
    ("qnn-2.34", f"{MAVEN}/qnn-runtime/2.34.0/qnn-runtime-2.34.0.aar",
     "3a9beecb274509087d9722c9363025728cbc0fbaca4d0f02e5568d5621522a94",
     ["QnnHtp", "QnnHtpPrepare", "QnnHtpV75Stub", "QnnHtpV75Skel", "QnnSystem"]),
    ("qnn-delegate-2.34", f"{MAVEN}/qnn-litert-delegate/2.34.0/qnn-litert-delegate-2.34.0.aar",
     "c4eb7f66d14e52c953a7d489c039ec8ecf7ea8e31c124d2e5b0445f8dd0a7317", ["QnnTFLiteDelegate"]),
    ("litert", "https://dl.google.com/dl/android/maven2/com/google/ai/edge/litert/litert/1.2.0/litert-1.2.0.aar",
     "fe78ecb1bc1588e08c4c80642f7e3fae1d1d4f1596bed7b698ba12a9c2fbe043", ["tensorflowlite_jni"]),
]


def main(*, hybrid_only=False):
    LIB.mkdir(parents=True, exist_ok=True)
    CACHE.mkdir(parents=True, exist_ok=True)
    assets = OUT/"assets/licenses"
    assets.mkdir(parents=True, exist_ok=True)
    for name, url, digest, components in FILES:
        dest = CACHE/(name+".aar")
        if not dest.exists():
            subprocess.run(["curl.exe" if os.name == "nt" else "curl", "-fsSL", "--retry", "3",
                            url, "-o", str(dest)], check=True)
        if hashlib.sha256(dest.read_bytes()).hexdigest() != digest:
            raise ValueError("Unexpected AAR digest for "+name)
        with zipfile.ZipFile(dest) as archive:
            for component in components:
                filename = "lib"+component+".so"
                (LIB/filename).write_bytes(archive.read("jni/arm64-v8a/"+filename))
            if name.startswith("qnn-delegate"):
                (OUT/"QnnTFLiteDelegate.h").write_bytes(archive.read("headers/QNN/QnnTFLiteDelegate.h"))
            for file in archive.namelist():
                if Path(file).name.lower().startswith(("license","notice")):
                    (assets/(name+"-"+Path(file).name)).write_bytes(archive.read(file))
    # Only the opaque TfLiteDelegate is needed by the public QNN C header.
    header = OUT/"tensorflow/lite/c/common.h"
    header.parent.mkdir(parents=True, exist_ok=True)
    header.write_text("typedef struct TfLiteDelegate TfLiteDelegate;\n", encoding="ascii")
    if hybrid_only:
        return
    model = (ROOT/"native/jmbackend/src/artcnn2.tflite").read_bytes()
    if hashlib.sha256(model).hexdigest() != "c3cb65dbd5bcb75b18d43996343e9b354986adb09a61e7413aa89a681c45f4d1":
        raise ValueError("Unexpected model")
    (OUT/"model.inc").write_text(",".join(map(str,model)),encoding="ascii")
    host = "windows-x86_64" if sys.platform == "win32" else "linux-x86_64"
    tools = Path(os.environ["ANDROID_NDK_HOME"])/"toolchains/llvm/prebuilt"/host
    clang = tools/"bin"/("clang.exe" if sys.platform == "win32" else "clang")
    subprocess.run([str(clang),"--target=aarch64-linux-android24","-O3","-shared","-fPIC",
                    "-Wl,-z,max-page-size=16384","-Wl,-z,defs","-I"+str(OUT),str(ROOT/"scripts/htp.c"),
                    "-L"+str(LIB),"-lQnnTFLiteDelegate","-ltensorflowlite_jni","-ldl","-lm",
                    "-o",str(LIB/"libjasmine_htp.so")],check=True)


if __name__ == "__main__":
    standalone = sys.argv[1:] == ["--hybrid-only"]
    main(hybrid_only=standalone)
    if standalone or os.environ.get("JASMINE_HYBRID") == "true":
        subprocess.run([sys.executable, ROOT/"scripts/hybrid/build.py"], check=True)
