import struct, sys, zipfile, io, tempfile, os

# 提取 ipa 内 Mach-O，解析 LC_SYMTAB，给出给定偏移所属符号
def load_symbols(binpath):
    with open(binpath, "rb") as f:
        data = f.read()
    magic = struct.unpack_from("<I", data, 0)[0]
    assert magic == 0xFEEDFACF, hex(magic)
    ncmds = struct.unpack_from("<I", data, 16)[0]
    off = 32
    syms = []
    strtab_off = strtab_size = symoff = nsyms = 0
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from("<II", data, off)
        if cmd == 0x19:  # LC_SEGMENT_64
            segname = data[off+8:off+24].rstrip(b"\0").decode()
            if segname == "__TEXT":
                vmaddr = struct.unpack_from("<Q", data, off+24)[0]
        elif cmd == 0x2:  # LC_SYMTAB
            symoff, nsyms, stroff, strsize = struct.unpack_from("<IIII", data, off+8)
        off += cmdsize
    base = vmaddr  # main executable, image base = vmaddr of __TEXT
    for i in range(nsyms):
        entry = symoff + i * 16
        n_strx, n_type, n_sect, n_desc, n_value = struct.unpack_from("<IBBQQ", data, entry)
        if n_type & 0x0E == 0x0E and n_value:  # N_SECT defined symbol
            end = data.index(b"\0", stroff + n_strx)
            name = data[stroff + n_strx:end].decode("utf-8", "replace")
            if name:
                syms.append((n_value - base, name))
    syms.sort()
    return syms

def lookup(syms, offset):
    best = None
    for addr, name in syms:
        if addr <= offset:
            best = (addr, name)
        else:
            break
    if best is None:
        return "?"
    return f"{best[1]} +{offset - best[0]}"

if __name__ == "__main__":
    ipa = sys.argv[1]
    offsets = [int(x, 0) for x in sys.argv[2:]]
    syms = load_symbols(ipa)
    print(f"{len(syms)} symbols")
    for o in offsets:
        print(hex(o), "->", lookup(syms, o))
