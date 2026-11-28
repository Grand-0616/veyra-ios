import struct, sys
from capstone import *
from capstone.arm64 import *

BIN = sys.argv[1]
data = open(BIN, "rb").read()
ncmds = struct.unpack_from("<I", data, 16)[0]
segs = []
p = 32
for _ in range(ncmds):
    cmd, cmdsize = struct.unpack_from("<II", data, p)
    if cmd == 0x19:
        name = data[p+8:p+24].rstrip(b"\0").decode()
        vmaddr, vmsize, fileoff, filesize = struct.unpack_from("<QQQQ", data, p+24)
        segs.append((name, vmaddr, vmsize, fileoff, filesize))
    p += cmdsize
BASE = 0x100000000

def off2va(off):
    for name, vmaddr, vmsize, fileoff, filesize in segs:
        if fileoff <= off < fileoff + filesize:
            return vmaddr + (off - fileoff)
    return None

sel = b"dataWithJSONObject:options:error:\x00"
pos = data.find(sel)
sel_off = pos  # file offset == va-BASE since __TEXT vmaddr=fileoff+BASE here
print("selector string at file off", hex(pos), "va", hex(BASE+pos))

# selref slots: 8-byte entries whose low 36 bits == sel_off (chained rebase)
slot_vas = []
for i in range(0, len(data)-8, 8):
    v = struct.unpack_from("<Q", data, i)[0]
    if (v & 0xFFFFFFFFF) == sel_off and ((v >> 62) & 1) == 0:
        va = off2va(i)
        if va: slot_vas.append(va)
print("selref slot VAs:", [hex(v) for v in slot_vas])

# also 'jsonObject' maybe later

text = [s for s in segs if s[0] == "__TEXT"][0]
md = Cs(CS_ARCH_ARM64, CS_MODE_LITTLE_ENDIAN); md.detail = True
insns = list(md.disasm(data[text[3]:text[3]+text[4]], BASE))

# find every adrp/ldr or adrp/add pair hitting slots, then nearest bl
hits = []
for idx, ins in enumerate(insns):
    if ins.mnemonic != "adrp": continue
    try:
        page = ins.operands[1].imm
    except Exception:
        continue
    reg = ins.reg_name(ins.operands[0].reg)
    for k in range(idx+1, min(idx+9, len(insns))):
        n = insns[k]
        if n.mnemonic == "ldr" and len(n.operands) == 2 and n.operands[1].type == ARM64_OP_MEM \
           and n.reg_name(n.operands[1].mem.base) == reg:
            t = page + n.operands[1].mem.disp
            if t in slot_vas:
                hits.append((ins.address, n.address))
            break
        if n.mnemonic == "add" and len(n.operands) == 3 and n.operands[2].type == ARM64_OP_IMM \
           and n.reg_name(n.operands[1].reg) == reg:
            t = page + n.operands[2].imm
            if t in slot_vas:
                hits.append((ins.address, n.address))
            break

print("call sites:", len(hits))
for a, b in hits:
    # find bl after b within 16 insns
    k = next(i for i, x in enumerate(insns) if x.address == b)
    bl = None
    for n in insns[k:k+16]:
        if n.mnemonic == "bl":
            bl = n
            break
    print(f"adrp @0x{a:x} off 0x{a-BASE:x} ; use@0x{b:x}" + (f" ; bl 0x{bl.address:x} -> {bl.op_str}" if bl else ""))
