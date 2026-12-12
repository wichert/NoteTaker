# Convert a Parakeet ONNX export to fp16, keeping fp32 inputs and outputs.
# Shape inference runs file-to-file first (the encoder is over the 2 GB protobuf limit),
# so the converter knows every tensor's type.
import sys, os, onnx
import onnx.external_data_helper
from onnx import shape_inference
from onnxconverter_common import float16
src, dst = sys.argv[1], sys.argv[2]

def downstream(g, start):
    seen, names, changed = set(start), set(), True
    while changed:
        changed = False
        for n in g.node:
            if n.name not in names and any(i in seen for i in n.input):
                names.add(n.name); seen.update(n.output); changed = True
    return names

def length_only_nodes(m):
    """Nodes fed by integer inputs (lengths, states) but not by float inputs: keep these fp32.
    fp16 holds integers exactly only up to 2048, and frame counts go past that."""
    g = m.graph
    ints = [i.name for i in g.input if i.type.tensor_type.elem_type != onnx.TensorProto.FLOAT]
    floats = [i.name for i in g.input if i.type.tensor_type.elem_type == onnx.TensorProto.FLOAT]
    block = downstream(g, ints) - downstream(g, floats)
    print(m.graph.name or "model", "int inputs", ints, "-> keeping", len(block), "nodes fp32")
    return list(block)
os.makedirs(dst, exist_ok=True)
for name in ["encoder-model.onnx", "decoder_joint-model.onnx"]:
    inferred = os.path.join(dst, "inferred-" + name)
    shape_inference.infer_shapes_path(os.path.join(src, name), inferred)
    m = onnx.load(inferred, load_external_data=False)
    onnx.external_data_helper.load_external_data_for_model(m, src)
    m16 = float16.convert_float_to_float16(m, keep_io_types=True, disable_shape_infer=True,
                                           node_block_list=length_only_nodes(m))
    os.remove(inferred)
    del m16.graph.value_info[:]  # stale fp32 types; ONNX Runtime infers them itself
    out = os.path.join(dst, name)
    for f in (out, out + ".data"):
        if os.path.exists(f): os.remove(f)
    onnx.save_model(m16, out, save_as_external_data=name.startswith("encoder"),
                    all_tensors_to_one_file=True, location=name + ".data", size_threshold=1024)
    print(name, "done")
