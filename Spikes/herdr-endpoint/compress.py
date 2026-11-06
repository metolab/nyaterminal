import sys, zlib, struct, os
d = sys.argv[1]
for name in ["seq", "top", "less"]:
    row = [name]
    for kind in ["endpoint", "control"]:
        p = os.path.join(d, f"raw-{kind}-{name}.bin")
        if not os.path.exists(p):
            row.append(f"{kind}: missing"); continue
        data = open(p, "rb").read()
        i, frames = 0, []
        while i < len(data):
            n = struct.unpack_from("<I", data, i)[0]; frames.append(data[i+4:i+4+n]); i += 4 + n
        c = zlib.compressobj(6)
        z = sum(len(c.compress(f)) + len(c.flush(zlib.Z_SYNC_FLUSH)) for f in frames)
        raw = sum(len(f) for f in frames)
        row.append(f"{kind}: {raw} B -> {z} B zlib ({raw / max(z,1):.1f}x)")
    print("  ".join(row))
