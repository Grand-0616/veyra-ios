import json, sys, glob

for path in sys.argv[1:]:
    print("=====", path)
    data = open(path, encoding="utf-8", errors="replace").read()
    dec = json.JSONDecoder()
    idx = 0
    objs = []
    # header on line1, body after; raw_decode twice
    while idx < len(data):
        while idx < len(data) and data[idx] in " \t\r\n":
            idx += 1
        if idx >= len(data):
            break
        try:
            obj, end = dec.raw_decode(data, idx)
            objs.append(obj)
            idx = end
        except json.JSONDecodeError:
            break
    d = objs[-1]
    print("time:", d.get("timestamp"))
    print("exception:", d.get("exception"))
    print("termination:", d.get("termination"))
    asi = d.get("asi")
    if asi:
        print("asi:", json.dumps(asi, ensure_ascii=False)[:600])
    imgs = d.get("usedImages", [])
    ct = d.get("faultingThread", 0)
    lb = d.get("lastExceptionBacktrace")
    frames = lb
    if not frames:
        th = d.get("threads", [])
        frames = th[ct].get("frames", []) if th else []
    print("faulting thread frames:")
    for fr in (frames or [])[:16]:
        ii = fr.get("imageIndex")
        nm = imgs[ii].get("name") if isinstance(ii, int) and ii < len(imgs) else "?"
        print(f"  {nm} +{fr.get('imageOffset')} {fr.get('symbol','')}+{fr.get('symbolLocation')}")
