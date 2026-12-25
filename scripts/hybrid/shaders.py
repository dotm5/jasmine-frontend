"""Adapt pinned SGSR and NIS to Vulkan compute at fixed 2x scale."""

import re
from pathlib import Path as P

u = P("upstream")


def read(p):
    return (u / p).read_text(encoding="utf-8-sig")


def put(name, t):
    P(name + ".comp").write_text(t, encoding="utf-8")
    P(name + "_r8.comp").write_text(t.replace("rgba8", "r8"), encoding="utf-8")


hdr = read("NIS_Main.glsl")
hdr = (
    hdr[: hdr.index('#include "NIS_Scaler.h"')]
    + read("NIS_Scaler.h")
    + "\n"
    + hdr[hdr.index("layout(local_size_x=") :]
)
hdr = hdr.replace("layout(set=0,binding=3)", "layout(rgba8,set=0,binding=3)").replace(
    "NVTEX_STORE(out_texture, dstCoord, NVCLAMP(op));",
    "if (dstX < int(kOutputViewportWidth) && dstY < int(kOutputViewportHeight)) { NVTEX_STORE(out_texture, dstCoord, NVCLAMP(op)); }",
)


# Fixed 2x scale: constant folding in tile layout. Explicitly expand
# statically bounded local array loops instead of relying on driver unroll.
def unroll(t):
    rx = re.compile(
        r"(?:NIS_UNROLL(?:_INNER)?\s+)?for \(NVI ([ijk]) = 0; \1 < (2|4|6); (?:\+\+\1|\1\+\+)\)\s*\{"
    )
    while True:
        matches = list(rx.finditer(t))
        if not matches:
            break
        m = matches[-1]
        v, n = m.groups()
        end = m.end()
        depth = 1
        while depth:
            depth += (t[end] == "{") - (t[end] == "}")
            end += 1
        body = t[m.end() : end - 1]
        t = (
            t[: m.start()]
            + "\n".join(
                "{" + re.sub(r"\b" + v + r"\b", str(j), body) + "}"
                for j in range(int(n))
            )
            + t[end:]
        )
    return t


hdr = unroll(hdr)
hdr = hdr.replace(
    "void NVScaler(NVU2 blockIdx",
    "#define kScaleX 0.5f\n#define kScaleY 0.5f\nvoid NVScaler(NVU2 blockIdx",
)
for name, bw, bh, threads, half in [("nis16", 16, 8, 128, 0)]:
    put(
        name,
        hdr.replace(
            "#define NIS_GLSL 1",
            f"#define NIS_GLSL 1\n#define NIS_BLOCK_WIDTH {bw}\n#define NIS_BLOCK_HEIGHT {bh}\n#define NIS_THREAD_GROUP_SIZE {threads}\n#define NIS_USE_HALF_PRECISION {half}\n",
        ),
    )
base = """#version 450
layout(local_size_x=16,local_size_y=8) in;
layout(set=0,binding=1) uniform sampler linearSampler;
layout(set=0,binding=2) uniform texture2D inTex;
layout(set=0,binding=3,rgba8) uniform writeonly image2D target;
#define ps0 sampler2D(inTex,linearSampler)
"""
start = """void main(){
 ivec2 pos=ivec2(gl_GlobalInvocationID.xy);
 ivec2 dims=imageSize(target);
 if(any(greaterThanEqual(pos,dims)))return;
 highp vec2 uv=(vec2(pos)+0.5)/vec2(dims);
"""
for name, filename in [("sgedge", "sgsr1_shader_mobile_edge_direction.frag")]:
    t = read(filename)
    t = t[t.index("precision mediump float;") :].replace(
        "// #define UseEdgeDirection", "#define UseEdgeDirection"
    )
    t = (
        t[: t.index("#if defined(UseUniformBlock)")]
        + t[t.index("float fastLanczos2") :]
    )
    t = (
        t.replace("highp vec2(", "vec2(")
        .replace(", mode)", ", OperationMode)")
        .replace(",mode)", ",OperationMode)")
    )
    t = (
        t.replace(
            "void main()\n{",
            start
            + """
 highp vec2 src=vec2(textureSize(ps0,0));
 highp vec4 info=vec4(1.0/src,src);
 vec4 out_Target0;
 """,
        )
        .replace("ViewportInfo[0]", "info")
        .replace("in_TEXCOORD0.xy", "uv")
        .replace("in_TEXCOORD0.x", "uv.x")
        .replace("in_TEXCOORD0.y", "uv.y")
    )
    t = t[: t.rfind("}")] + "imageStore(target,pos,out_Target0);\n}"
    put(name, base + t)


# Direct output keeps tile-local filtering coordinates and crops the 16 px
# output halo before writing into the shared, full resolution Android image.
def shared(name, target, store, args):
    shader = P(name + ".comp").read_text(encoding="utf8")
    assert store in shader
    if name == "sgedge":
        shader = shader.replace("imageSize(target)", "(textureSize(ps0,0)*2)")
    for mono in (False, True):
        plane = "layout(r8,set=0,binding=6) uniform writeonly image2D plane;" if mono else ""
        write = ("imageStore(plane, dst, color); imageStore(" + target +
                 ", dst, vec4(color.rrr,1.0));" if mono else
                 "imageStore(" + target + ", dst, color);")
        header = f"""
layout(push_constant) uniform Crop {{ ivec2 origin; ivec2 extent; }} tile;
{plane}
void outputPixel(ivec2 localPos, vec4 color) {{
    ivec2 delta = localPos - ivec2(16);
    if (any(lessThan(delta,ivec2(0))) || any(greaterThanEqual(delta,tile.extent))) return;
    ivec2 dst = tile.origin + delta;
    {write}
}}
"""
        start = shader.index(";", shader.index("image2D " + target)) + 1
        out = (shader[:start] + header + shader[start:]).replace(store, f"outputPixel({args});")
        suffix = "_shared_gray" if mono else "_shared"
        P(name + suffix + ".comp").write_text(out, encoding="utf8")


shared("sgedge", "target", "imageStore(target,pos,out_Target0);", "pos,out_Target0")
shared("nis16", "out_texture", "NVTEX_STORE(out_texture, dstCoord, NVCLAMP(op));",
       "ivec2(dstCoord),NVCLAMP(op)")
P("replay_gray.comp").write_text("""#version 450
layout(local_size_x=16,local_size_y=8) in;
layout(rgba8,set=0,binding=3) uniform writeonly image2D target;
layout(r8,set=0,binding=6) uniform readonly image2D plane;
void main(){
    ivec2 p=ivec2(gl_GlobalInvocationID.xy);
    if (any(greaterThanEqual(p,imageSize(target)))) return;
    imageStore(target,p,vec4(imageLoad(plane,p).rrr,1.0));
}
""", encoding="utf8")
