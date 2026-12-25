"""Verify and export a binary-only CI release; never publish native source/logs."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import zipfile

from check_backend_contract import inspect_bundle, check_frontend
from verify_local_apk import require, verify

ROOT = Path(__file__).resolve().parents[1]


def sha256(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def validate_revision(value):
    require(re.fullmatch(r"[0-9a-f]{40}", value) is not None, "Expected full Git revision")
    return value


def check_packaged_manifest(text):
    require('package="opensource.jasmine.local"' in text, "Unexpected Android package")
    for flag in ("enableOnBackInvokedCallback", "resizeableActivity"):
        require(re.search(rf"android:{flag}\([^\n]+0xffffffff", text), f"Missing Android flag: {flag}")
    require(re.search(r"android:windowSoftInputMode\([^\n]+0x10\b", text), "adjustResize is missing")


def check_signer(text, expected):
    match = re.search(r"Signer #1 certificate SHA-256 digest: ([0-9a-f]{64})", text)
    require(match is not None and match[1] == expected, "APK signer differs from the pinned update key")


def add_hybrid_sources(archive):
    # Explicit public inputs only. Do not include arbitrary workspace or native files.
    for name in ("build.py", "models.py", "fetch.py", "prepare.py", "shaders.py", "requirements.txt",
                 "hybrid.cpp", "npu.h", "gpu.h", "shared.h", "window.h", "README.md",
                 "GPL-3.0.txt", "HYBRID-NOTICE.txt"):
        archive.write(ROOT / "scripts/hybrid" / name, "scripts/hybrid/" + name)
    for name in ("htp.c", "build_snapdragon.py"):
        archive.write(ROOT / "scripts" / name, "scripts/" + name)
    for name in ("nv24.pickle", "C4F16_DS.onnx"):
        archive.write(ROOT / ".tmp/model-lab" / name, ".tmp/model-lab/" + name)
    for name in ("ArtCNN-LICENSE.txt", "CuNNy-LICENSE.txt", "NIS-LICENSE.txt", "SGSR-LICENSE.txt"):
        archive.write(ROOT / ".tmp/hybrid/package/assets/licenses" / name, "snapdragon/" + name)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--bundle", type=Path, required=True)
    parser.add_argument("--backend-sha", required=True)
    parser.add_argument("--edition", choices=("cpu","snapdragon"), default="cpu")
    args = parser.parse_args()
    accelerated = args.edition == "snapdragon"
    backend_sha = validate_revision(args.backend_sha)
    source_sha = validate_revision(os.environ["GITHUB_SHA"])
    actual_backend = subprocess.check_output(["git", "-C", str(ROOT / "native"), "rev-parse", "HEAD"], text=True).strip()
    require(actual_backend == backend_sha, "Backend checkout does not match the gitlink")
    bundle = args.bundle.resolve()
    backend = inspect_bundle(bundle)
    contract = check_frontend((ROOT / "lib/basic/methods.dart").read_text("utf-8"), backend["contract"])
    require(not contract["missing"], "Missing backend methods")
    apk = ROOT / "build/app/outputs/flutter-apk/app-release.apk"
    binary_report = verify(apk, bundle / backend["library"], snapdragon=accelerated, require_hybrid=accelerated)
    build_tools = Path(os.environ["ANDROID_HOME"]) / "build-tools/35.0.0"
    suffix = ".bat" if os.name == "nt" else ""
    signer = subprocess.check_output([str(build_tools / ("apksigner" + suffix)), "verify", "--print-certs", str(apk)], text=True)
    certificate = (ROOT / "ci/android-signing.sha256").read_text("utf-8").strip()
    check_signer(signer, certificate)
    subprocess.run([str(build_tools / ("zipalign.exe" if os.name == "nt" else "zipalign")), "-c", "-P", "16", "4", str(apk)], check=True)
    manifest_xml = subprocess.check_output([str(build_tools / ("aapt.exe" if os.name == "nt" else "aapt")), "dump", "xmltree", str(apk), "AndroidManifest.xml"], text=True)
    check_packaged_manifest(manifest_xml)
    if accelerated:
        hybrid = ROOT / ".tmp/hybrid/package/jniLibs/arm64-v8a/libjasmine_sr.so"
        require(binary_report["libraries"]["lib/arm64-v8a/libjasmine_sr.so"]["sha256"] == sha256(hybrid),
                "Packaged hybrid library differs from verified build")
        # Android defaults to extraction when the flag is omitted for legacy packaging.
        extract = re.search(r"android:extractNativeLibs\([^\n]+", manifest_xml)
        skel = binary_report["libraries"]["lib/arm64-v8a/libQnnHtpV75Skel.so"]
        require("libcdsprpc.so" in manifest_xml and skel["zip_compressed"] and
                (not extract or "0xffffffff" in extract[0]),
                "DSP access or native library extraction is missing")
    output = ROOT / "dist"
    output.mkdir(exist_ok=True)
    name = f"jasmine-local-{source_sha[:12]}-{args.edition}-arm64.apk"
    require(not (output / name).exists(), "Release APK already exists")
    shutil.copyfile(apk, output / name)
    notices = ("UPSTREAM-NOTICES.md", "upstream/jenny/README.md", "upstream/jmcomic-downloader/LICENSE")
    with zipfile.ZipFile(output / "licenses.zip", "w", zipfile.ZIP_DEFLATED) as archive:
        for relative in notices:
            archive.write(bundle / relative, relative)
        if accelerated:
            add_hybrid_sources(archive)
            for item in sorted((ROOT/".tmp/snapdragon/assets/licenses").iterdir()):
                archive.write(item, "snapdragon/"+item.name)
    coverage = json.loads((ROOT / ".tmp/api-coverage.json").read_text("utf-8"))
    require(coverage["runtime"]["active_success_envelopes"] > 0 and not coverage["dangling_bridge_calls"],
            "Typed runtime coverage is required before publishing")
    manifest = {
        "schema": 1, "edition": args.edition, "artifact": name, "sha256": sha256(output / name),
        "size": (output / name).stat().st_size, "sourceRevision": source_sha,
        "backendRevision": backend_sha, "backendLibrarySha256": backend["library_sha256"],
        "packageId": "opensource.jasmine.local", "abi": "arm64-v8a",
        "signingCertificateSha256": certificate, "flutter": "3.29.3",
        "ndk": backend["build"]["ndk"], "rust": backend["build"]["rust"],
        "workflowRun": f"https://github.com/{os.environ['GITHUB_REPOSITORY']}/actions/runs/{os.environ['GITHUB_RUN_ID']}",
        "checks": {"flutterTests": "passed", "backendTests": "passed", "readerFfiTests": "passed", "typedApiCoverage": coverage,
                   "signature": "passed", "zipAlignment16KiB": "passed", "adaptiveManifest": "passed"},
        "binaryVerification": binary_report,
        "deviceValidation": "pending", "liveApiValidation": "not run in CI",
    }
    report = "snapdragon-manifest.json" if accelerated else "build-manifest.json"
    (output / report).write_text(json.dumps(manifest, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    files = [name, report, "licenses.zip"]
    if accelerated:
        cpu = json.loads((output / "build-manifest.json").read_text(encoding="utf-8"))
        require(cpu["sourceRevision"] == source_sha and cpu["backendRevision"] == backend_sha and
                cpu["edition"] == "cpu" and sha256(output/cpu["artifact"]) == cpu["sha256"],
                "CPU and Snapdragon release must use the same revisions")
        files.extend([cpu["artifact"], "build-manifest.json"])
    (output / "SHA256SUMS.txt").write_text("".join(f"{sha256(output / item)}  {item}\n" for item in files), encoding="utf-8")
    (output / "release-notes.md").write_text(
        "## Jasmine Android ARM64\n\n"
        "Android 版本码 63。两个安装包共用签名、包名和应用数据，选择其中一个覆盖安装即可。\n\n"
        "- 自由放大滚动默认支持 8× 手势缩放，双击默认 2×，保留已设置的倍率。放大后可拖至首尾边缘。\n"
        "- 修正双指缩放跨过原始比例时页面重载的问题。保留当前画面，手势结束后继续处理增强图。\n"
        "- 适配 960 × 1280、1024 × 1360 和 1080 × 1440 页面的 4× 放大，离屏后释放大图。\n"
        "- **CPU** 通用精简版，保留五种增强算法，不附带高通运行库。\n"
        "- **Snapdragon** 为骁龙 8 Gen 3（SM8650）适配 Hexagon V75，使用 ArtCNN C4F16 2× 至 5× 和 QNN FP16。"
        "启动后后台预热。加速器未通过画质与速度测试时依次尝试系统加速器、GPU 和 CPU。\n"
        "- 在设置 → 阅读体验 → 图片超分中启用，骁龙版提供硬件检测和最近一页的处理时间。"
        "全新配置下骁龙版优先增强宽度小于屏幕短边的页面，保留原有手动选择。动图及超限图片显示原图。\n"
        "- 连续滚动、单页和双页阅读会按节奏安排任务。稳定阅读时骁龙版提前增强 1–3 页，快速跳页时暂停，停稳后优先处理当前页。\n"
        "- 骁龙版在适配设备上为 2× 和 4× 自动选择 CuNNy 4×24 NVL 或 ArtCNN DS。"
        "4× 使用 SGSR 或 NIS 完成第二段，支持详情预热、灰度 R8 缓存和 Vulkan 共享纹理。"
        "3× 和 5× 沿用原有多次神经放大与面积缩放。\n"
        "- 在阅读设置查看逐页耗时。ADB 诊断详见 [说明](https://github.com/dotm5/jasmine-frontend/blob/master/docs/CI-RELEASE.md)。\n\n"
        f"前端：`{source_sha}`\n\n后端：`{backend_sha}`\n\n"
        "附 APK、SHA256SUMS.txt、构建清单和 licenses.zip（含 CuNNy LGPLv3 许可、原始权重与混合库重建脚本）。\n", encoding="utf-8")
    print(json.dumps({"artifact": name, "sha256": manifest["sha256"]}))


if __name__ == "__main__":
    main()
