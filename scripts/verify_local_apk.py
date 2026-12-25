"""Verify an ARM64 APK contains exactly the supplied backend JNI library.

Static package checks only. Signature and ZIP alignment checks are performed by
Android's apksigner/zipalign in build-android.ps1; device tests are separate.
"""
import argparse
import hashlib
import json
from pathlib import Path
import struct
import zipfile


MATERIAL_ICON_FONT = "assets/flutter_assets/fonts/MaterialIcons-Regular.otf"
FONT_MANIFEST = "assets/flutter_assets/FontManifest.json"
# Flutter is pinned to 3.29.3, whose complete Material Icons font is about
# 1.57 MiB. A tree-shaken font in this project is only about 16 KiB and has
# already omitted icon codepoints that remain reachable in the release UI.
MIN_COMPLETE_MATERIAL_ICON_FONT_SIZE = 1_000_000


def require(condition, message):
    if not condition:
        raise ValueError(message)


def inspect_elf(data):
    require(len(data) >= 64 and data[:6] == b"\x7fELF\x02\x01", "Expected little-endian ELF64")
    elf_type, machine = struct.unpack_from("<HH", data, 16)
    require(elf_type == 3 and machine == 183, "Expected ARM64 shared library")
    phoff, shoff = struct.unpack_from("<QQ", data, 32)
    phsize, phnum, shsize, shnum, _ = struct.unpack_from("<HHHHH", data, 54)
    require(phsize >= 56 and shsize >= 64, "Invalid ELF entry sizes")
    require(phoff + phsize * phnum <= len(data) and shoff + shsize * shnum <= len(data), "Truncated ELF tables")
    alignments = []
    for index in range(phnum):
        kind, _, offset, virtual, _, _, _, alignment = struct.unpack_from("<IIQQQQQQ", data, phoff + phsize * index)
        if kind == 1:
            require(alignment >= 16384 and alignment & (alignment - 1) == 0, "PT_LOAD alignment below 16 KiB")
            require(offset % alignment == virtual % alignment, "PT_LOAD offset/address alignment mismatch")
            alignments.append(alignment)
    require(alignments, "ELF has no loadable segment")
    sections = [struct.unpack_from("<IIQQQQIIQQ", data, shoff + shsize * i) for i in range(shnum)]
    exports = set()
    for section in sections:
        if section[1] != 11:  # SHT_DYNSYM
            continue
        require(section[9] >= 24 and section[6] < len(sections), "Invalid dynamic symbol table")
        strings_section = sections[section[6]]
        strings = data[strings_section[4]:strings_section[4] + strings_section[5]]
        for offset in range(section[4], section[4] + section[5], section[9]):
            name, info, _, index, _, _ = struct.unpack_from("<IBBHQQ", data, offset)
            if index != 0 and info & 15 == 2 and info >> 4 in (1, 2):
                exports.add(strings[name:].split(b"\0", 1)[0].decode("utf-8", "replace"))
    return {"machine": "AArch64", "load_segment_alignments": alignments}, exports


SNAPDRAGON_LIBS = {
    "libjasmine_htp.so", "libQnnHtp.so", "libQnnHtpPrepare.so", "libQnnHtpV75Skel.so",
    "libQnnHtpV75Stub.so", "libQnnSystem.so", "libQnnTFLiteDelegate.so", "libtensorflowlite_jni.so",
}


def verify(apk, library, snapdragon=False, require_hybrid=False):
    expected = hashlib.sha256(library.read_bytes()).hexdigest()
    native_entry = "lib/arm64-v8a/librust.so"
    with zipfile.ZipFile(apk) as archive:
        names = archive.namelist()
        require(len(names) == len(set(names)), "Duplicate APK ZIP entries")
        native_files = [name for name in names if name.startswith("lib/") and name.endswith(".so")]
        require({name.split("/")[1] for name in native_files} == {"arm64-v8a"}, "Unexpected packaged ABI")
        require(native_entry in names and "AndroidManifest.xml" in names and "classes.dex" in names, "Incomplete APK")
        require(FONT_MANIFEST in names, "Missing Flutter font manifest")
        font_manifest = json.loads(archive.read(FONT_MANIFEST))
        material_families = [entry for entry in font_manifest if entry.get("family") == "MaterialIcons"]
        require(len(material_families) == 1, "Missing MaterialIcons font family")
        material_assets = {font.get("asset") for font in material_families[0].get("fonts", [])}
        require("fonts/MaterialIcons-Regular.otf" in material_assets, "MaterialIcons font asset is not registered")
        require(MATERIAL_ICON_FONT in names, "MaterialIcons font asset is not packaged")
        material_icon_font_size = archive.getinfo(MATERIAL_ICON_FONT).file_size
        require(
            material_icon_font_size >= MIN_COMPLETE_MATERIAL_ICON_FONT_SIZE,
            "MaterialIcons font was tree-shaken; release icons may render as missing-glyph boxes",
        )
        packaged = {Path(n).name for n in native_files}
        extras = {n for n in packaged if n.startswith(("libQnn", "libtensorflowlite", "libjasmine_htp"))}
        require(extras == (SNAPDRAGON_LIBS if snapdragon else set()), "Wrong accelerator libraries for edition")
        if require_hybrid:
            require("libjasmine_sr.so" in packaged, "Missing Snapdragon hybrid library")
        if "libjasmine_sr.so" in packaged:
            require(any(b"Lopensource/jmtt2mic/PageTextures;" in archive.read(n)
                        for n in names if n.startswith("classes") and n.endswith(".dex")),
                    "Missing Android page texture bridge")
            for notice in ("GPL-3.0.txt", "HYBRID-NOTICE.txt"):
                require("assets/licenses/" + notice in names, f"Missing {notice}")
            require(snapdragon, "Hybrid library in CPU build")
            for component in ("ArtCNN", "CuNNy", "NIS", "SGSR"):
                require(f"assets/licenses/{component}-LICENSE.txt" in names,
                        f"Missing {component} notices")
        if snapdragon:
            require("assets/licenses/qnn-2.34-NOTICE.txt" in names, "Missing Qualcomm notices")
        libraries = {}
        for name in native_files:
            data = archive.read(name)
            if Path(name).name == "libQnnHtpV75Skel.so":
                # DSP object, never mapped as an Android ARM shared library.
                require(hashlib.sha256(data).hexdigest() ==
                        "4140ec7102c15d9b942ea575b83ede682dd5f0f1db4fdd5f65574c5d567f196c",
                        "Unexpected V75 DSP binary")
                report, exports = {"machine": "Hexagon V75"}, set()
            else:
                report, exports = inspect_elf(data)
            if Path(name).name == "libjasmine_sr.so":
                require({"sr_run", "sr_release", "sr_trim", "sr_cancel", "sr_warm",
                         "sr_transfer", "sr_pipeline", "sr_unmap", "sr_preparing", "sr_warm_gpu",
                         "jasmine_htp_cache", "jasmine_htp_supported",
                         "Java_opensource_jmtt2mic_PageTextures_bind",
                         "Java_opensource_jmtt2mic_PageTextures_bindGpu"} <= exports,
                        "Missing hybrid reader exports")
            if Path(name).name == "libjasmine_htp.so":
                require({"jasmine_htp_open", "jasmine_htp_close", "jasmine_htp_vote",
                         "jasmine_htp_run"} <= exports, "Missing HTP adapter exports")
            report["sha256"] = hashlib.sha256(data).hexdigest()
            report["size"] = len(data)
            report["zip_compressed"] = archive.getinfo(name).compress_type != zipfile.ZIP_STORED
            if name == native_entry:
                require(report["sha256"] == expected, "Packaged JNI library differs from the supplied backend")
                required_exports = {"Java_opensource_jenny_Jni_init", "Java_opensource_jenny_Jni_invoke"}
                require(required_exports <= exports, "Missing JNI exports")
                reading_exports = {"convert_zh_ffi", "free_str_ffi", "upscale_page_rgba_ffi", "free_page_bytes_ffi", "reader_accelerator_ffi",
                                   "upscale_page_job_ffi", "cancel_page_job_ffi"}
                require(reading_exports <= exports, "Missing reader FFI exports")
                report["reader_exports"] = sorted(reading_exports)
                report["jni_exports"] = sorted(required_exports)
                report["matches_supplied_library"] = True
            libraries[name] = report
    return {
        "apk_sha256": hashlib.sha256(apk.read_bytes()).hexdigest(),
        "expected_library_sha256": expected, "abi": "arm64-v8a", "libraries": libraries,
        "material_icons": {"asset": MATERIAL_ICON_FONT, "size": material_icon_font_size, "complete_font": True},
        "scope": "Static package/ELF checks only; no device execution or live API validation",
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("apk", type=Path)
    parser.add_argument("--library", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--snapdragon", action="store_true")
    args = parser.parse_args()
    report = verify(args.apk, args.library, snapdragon=args.snapdragon)
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(json.dumps(report, indent=2))


if __name__ == "__main__":
    main()
