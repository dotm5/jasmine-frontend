"""Convert the two pinned networks to fixed-size FP32 TFLite graphs."""

import hashlib
import pickletools
import urllib.request
from pathlib import Path as P

import flatbuffers
import numpy as np
import onnx
import tflite as t

pinned = {
    "C4F16_DS": "8065b044b20912d00aa401d1cc67228ad03ba40f",
    "nv24": "f8e873ced17411ecb602301a1ec6960f2dbaff1b",
}


def source(key):
    if key.startswith("C"):
        f = P(key + ".onnx")
        path = (
            "Artoriuz/ArtCNN/0837e5326e710f49e2ab0a8d995da0708047442e/ONNX/ArtCNN_"
            + f.name
        )
    else:
        f = P(key + ".pickle")
        path = (
            "funnyplanter/CuNNy/906031bb00c15dd6a6bbbaa21c0eb0b724ca8437/pretrained/"
            + "4x24"
            + "-NVL.pickle"
        )
    if f.exists():
        raw = f.read_bytes()
    else:
        raw = urllib.request.urlopen(
            "https://raw.githubusercontent.com/" + path, timeout=40
        ).read()
    if hashlib.sha1(b"blob %d\0" % len(raw) + raw).hexdigest() != pinned[key]:
        raise ValueError("Unexpected model " + key)
    if not f.exists():
        f.write_bytes(raw)
    return raw


def weights(key):
    if key[0] == "C":
        m = onnx.load_model_from_string(source(key))
        assert [op.op_type for op in m.graph.node] == ["Conv"] + [
            "Conv",
            "Relu",
        ] * 4 + ["Conv", "Add", "Conv", "DepthToSpace", "Clip"]
        ws = {x.name: onnx.numpy_helper.to_array(x) for x in m.graph.initializer}
        return [
            (ws[op.input[1]], ws[op.input[2]])
            for op in m.graph.node
            if op.op_type == "Conv"
        ]
    # Read the known arrays only. Never unpickle, import, or execute model code.
    seq = [
        np.frombuffer(s, "<f4")
        for op, s, _ in pickletools.genops(source(key))
        if op.name == "BYTEARRAY8"
    ]
    c = 24
    assert len(seq) == 8
    return (
        [(seq[0].reshape(c, 3, 3, 3), seq[1])]
        + [(a.reshape(c, c, 3, 3), np.zeros(c, "f")) for a in seq[2:-2]]
        + [
            (
                seq[-2]
                .reshape(3, 4, c, 3, 3)
                .transpose(1, 0, 2, 3, 4)
                .reshape(12, c, 3, 3),
                seq[-1].reshape(3, 4).T.flatten(),
            )
        ]
    )


def skipweights():
    w = np.zeros((12, 3, 3, 3), "f")
    for k in range(4):
        v = np.array([1, 3, 0], "f") / 4
        for c in range(3):
            w[k * 3 + c, c] = np.outer(v[::-1] if k & 2 else v, v[::-1] if k & 1 else v)
    return w


def generate(key, n):
    b = flatbuffers.Builder(65000)

    def vec(vals, refs=False):
        b.StartVector(4, len(vals), 4)
        for v in reversed(vals):
            (b.PrependUOffsetTRelative if refs else b.PrependInt32)(int(v))
        return b.EndVector()

    def obj(name, **attrs):
        getattr(t, name + "Start")(b)
        for k, v in attrs.items():
            getattr(t, name + "Add" + k)(b, v)
        return getattr(t, name + "End")(b)

    bufs = [obj("Buffer")]
    codes = [
        obj("OperatorCode", DeprecatedBuiltinCode=k, BuiltinCode=k, Version=1)
        for k in [t.BuiltinOperator.CONV_2D, t.BuiltinOperator.ADD]
    ]
    tensors = []
    ops = []
    macs = 0

    def tensor(dims, a=None):
        if a is not None:
            bufs.append(
                obj("Buffer", Data=b.CreateByteVector(a.astype("<f4").tobytes()))
            )
        tensors.append(
            obj(
                "Tensor",
                Shape=vec(dims),
                Type=t.TensorType.FLOAT32,
                Buffer=0 if a is None else len(bufs) - 1,
                Name=b.CreateString("t" + str(len(tensors))),
            )
        )
        return len(tensors) - 1

    def op(code, ins, co, opt):
        out = tensor([1, n, n, co])
        kind = t.BuiltinOptions.AddOptions if code else t.BuiltinOptions.Conv2DOptions
        ops.append(
            obj(
                "Operator",
                OpcodeIndex=code,
                Inputs=vec(ins),
                Outputs=vec([out]),
                BuiltinOptionsType=kind,
                BuiltinOptions=opt,
            )
        )
        return out

    def conv(x, w, d, act=0):
        nonlocal macs
        co, ci = w.shape[:2]
        assert d.shape == (co,) and np.isfinite(w).all() and np.isfinite(d).all()
        macs += w.size
        ins = [x, tensor([co, 3, 3, ci], w.transpose(0, 2, 3, 1)), tensor([co], d)]
        opts = obj(
            "Conv2DOptions",
            Padding=t.Padding.SAME,
            StrideW=1,
            StrideH=1,
            FusedActivationFunction=act,
        )
        return op(0, ins, co, opts)

    rgb = key.startswith("nv")
    x = tensor([1, n, n, 3 if rgb else 1])
    layers = weights(key)
    for i, (w, d) in enumerate(layers):
        last = i == len(layers) - 1
        if not rgb:
            x = conv(x, w, d, t.ActivationFunctionType.RELU if 1 <= i <= 4 else 0)
            if i == 0:
                skip = x
            if i == 5:
                x = op(1, [x, skip], len(d), obj("AddOptions"))
        else:
            # Fused ReLU6(6x) / 6 = clip(x,0,1). Keep all inner features scaled by 6.
            x = conv(
                x,
                w * (6 if i == 0 else 1 / 6 if last else 1),
                d * (1 if last else 6),
                0 if last else t.ActivationFunctionType.RELU6,
            )
    if rgb:
        skip = conv(0, skipweights(), np.zeros(12, "f"))
        x = op(1, [x, skip], 12, obj("AddOptions"))
    name = key
    sg = obj(
        "SubGraph",
        Tensors=vec(tensors, True),
        Inputs=vec([0]),
        Outputs=vec([x]),
        Operators=vec(ops, True),
        Name=b.CreateString("main"),
    )
    m = obj(
        "Model",
        Version=3,
        OperatorCodes=vec(codes, True),
        Subgraphs=vec([sg], True),
        Description=b.CreateString(name),
        Buffers=vec(bufs, True),
    )
    b.Finish(m, file_identifier=b"TFL3")
    P(f"{name}_{n}.tflite").write_bytes(b.Output())
    return (
        name,
        n,
        3 if rgb else 1,
        len(ops),
        sum(w.size + d.size for w, d in layers),
        macs,
    )


if __name__ == "__main__":
    for key in pinned:
        print("Built", generate(key, 256))
