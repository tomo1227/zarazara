#!/usr/bin/env python3
"""Convert KAIR, YOND and nonlocal-matchfilter checkpoints to the flat files bundled with the app.

    curl -LO https://github.com/cszn/KAIR/releases/download/v1.0/dncnn_color_blind.pth
    curl -LO https://github.com/cszn/KAIR/releases/download/v1.0/ffdnet_color.pth
    python3 -I tools/convert_kair_weights.py dncnn_color_blind.pth dncnn_color_blind.weights

    curl -LO https://huggingface.co/spaces/hansen97/YOND/resolve/main/checkpoints/Gaussian/Gaussian_GRU_mix_5to50_norm_noclip_last_model.pth
    python3 -I tools/convert_kair_weights.py --half Gaussian_GRU_mix_5to50_norm_noclip_last_model.pth yond.weights
    curl -LO https://github.com/cszn/KAIR/releases/download/v1.0/drunet_color.pth
    python3 -I tools/convert_kair_weights.py --half drunet_color.pth drunet_color.weights
    curl -LO https://github.com/MIA-UIB/nonlocal-matchfilter/releases/download/v1.0.0/rawnoise_25_15_9nbr.ckpt
    python3 -I tools/convert_kair_weights.py --half rawnoise_25_15_9nbr.ckpt nonlocal_raw.weights

The output holds little-endian float32 values, or float16 with --half: for every convolution in order,
its kernel (output, input, height, width) followed by its bias. PyTorch is not
needed, and the unpickler only accepts tensors, so no checkpoint code runs.
"""

import collections
import pickle
import struct
import sys
import zipfile


class Storage:
    def __init__(self, key):
        self.key = key


def rebuild_tensor(storage, offset, size, stride, *_):
    expected, contiguous = 1, []
    for length in reversed(size):
        contiguous.insert(0, expected)
        expected *= length
    if tuple(stride) != tuple(contiguous):
        raise ValueError("only contiguous tensors are supported")
    return storage.key, offset, tuple(size), expected


class Ignored:
    """Stands in for the training settings stored next to the weights."""

    def __init__(self, *_, **__):
        pass

    def __setstate__(self, _):
        pass


class TensorUnpickler(pickle.Unpickler):
    ALLOWED = {
        ("collections", "OrderedDict"): collections.OrderedDict,
        ("torch._utils", "_rebuild_tensor_v2"): rebuild_tensor,
        ("torch", "FloatStorage"): "float32",
        ("collections", "defaultdict"): collections.defaultdict,
        ("__builtin__", "dict"): dict,
        ("__builtin__", "list"): list,
        ("__builtin__", "long"): int,
        ("typing", "Any"): Ignored,
    }

    def find_class(self, module, name):
        if module.startswith("omegaconf."):
            return Ignored
        try:
            return self.ALLOWED[module, name]
        except KeyError:
            raise pickle.UnpicklingError(f"refusing {module}.{name}") from None

    def persistent_load(self, saved):
        if saved[0] != "storage" or saved[1] != "float32":
            raise pickle.UnpicklingError("only float32 storages are supported")
        return Storage(saved[2])


def read_zip(path):
    with zipfile.ZipFile(path) as archive:
        names = archive.namelist()
        root = next(n for n in names if n.endswith("/data.pkl")).removesuffix("data.pkl")
        with archive.open(root + "data.pkl") as file:
            state = TensorUnpickler(file).load()
        data = {n.removeprefix(root + "data/"): archive.read(n) for n in names if n.startswith(root + "data/")}
    return state, data


def read_legacy(path):
    with open(path, "rb") as file:
        for _ in range(3):  # magic number, protocol version, system info
            TensorUnpickler(file).load()
        state = TensorUnpickler(file).load()
        data = {}
        for key in TensorUnpickler(file).load():
            (count,) = struct.unpack("<q", file.read(8))
            data[key] = file.read(count * 4)
    return state, data


def main():
    half = sys.argv[1] == "--half"
    source, destination = sys.argv[2 if half else 1 :]
    state, data = (read_zip if zipfile.is_zipfile(source) else read_legacy)(source)
    state = state.get("state_dict", state)
    with open(destination, "wb") as output:
        for name, (key, offset, size, count) in state.items():
            values = data[key][offset * 4 : (offset + count) * 4]
            if len(values) != count * 4:
                raise ValueError(f"{name} is truncated")
            print(name, size)
            if half:
                values = struct.pack(f"<{count}e", *struct.unpack(f"<{count}f", values))
            output.write(values)


main()
