import struct
from capstone import *
from capstone.arm64 import *

BIN = r"C:\Users\XHW\AppData\Local\Temp\ips-bin\Veyra.bin"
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

def seg_for_off(off):
    for name, vmaddr, vmsize, fileoff, filesize in segs:
        if fileoff <= off < fileoff + filesize:
            return name, vmaddr, fileoff, filesize
    return None

def off2va(off):
    for name, vmaddr, vmsize, fileoff, filesize in segs:
        if fileoff <= off < fileoff + filesize:
            return vmaddr + (off - fileoff)
    return None

def va2off(va):
    for name, vmaddr, vmsize, fileoff, filesize in segs:
        if vmaddr <= va < vmaddr + filesize:
            return fileoff + (va - vmaddr)
    return None

BASE = 0x100000000

# 1) locate selector string
sel = b"dataWithJSONObject:options:error:\x00"
pos = data.find(sel)
print("selector string file off:", hex(pos), "segment:", seg_for_off(pos))
sel_va = off2va(pos)
print("selector va:", hex(sel_va))

# 2) find its selref slot (8-byte pointer equal to sel_va) anywhere in file
slot_vas = []
i = 0
while True:
    i = data.find(struct.pack("<Q", sel_va), i)
    if i < 0: break
    if off2va(i): slot_vas.append(off2va(i))
    i += 8
print("selref slots:", [hex(v) for v in slot_vas])

# also find class NSJSONSerialization ref: class ref points to objc class struct in __objc_classlist; simpler: find cfstring "NSJSONSerialization"? ObjC class refs store pointer to class in __objc_data; skip.

# 3) scan executable segment for adrp/ldr or adrp/add loading these slot addresses
text_seg = [s for s in segs if s[0] == "__TEXT"][0]
start, size = text_seg[3], text_seg[4]
md = Cs(CS_ARCH_ARM64, CS_MODE_LITTLE_ENDIAN)
md.detail = True

hits = []
code = data[start:start+size]
for ins in md.disasm(code, BASE):
    if ins.mnemonic in ("adrp", "add", "ldr"):
        pass
    # combine adrp+next
# simpler: iterate with manual pairing
insns = list(md.disasm(code, BASE))
adrp_val = {}
for idx, ins in enumerate(insns):
    if ins.mnemonic == "adrp":
        try:
            imm = ins.operands[1].imm
        except Exception:
            continue
        adrp_val[ins.address + 4] = (ins.reg_name(ins.operands[0].reg), imm)
    # detect usage within next 8 instructions
    for k in range(1, 9):
        j = idx + k
        if j >= len(insns): break
        n = insns[j]
        if n.mnemonic == "ldr" and len(n.operands) == 2 and n.operands[1].type == ARM64_OP_MEM:
            base_reg = n.reg_name(n.operands[1].mem.base)
            if ins.mnemonic == "adrp" and ins.reg_name(ins.operands[0].reg) == base_reg:
                target = ins.operands[1].imm + n.operands[1].mem.disp
                if target in slot_vas:
                    hits.append((ins.address, n.address, target))
                break
        if n.mnemonic == "add" and len(n.operands) == 3 and ins.mnemonic == "adrp":
            if n.reg_name(n.operands[1].reg) == ins.reg_name(ins.operands[0].reg) and n.operands[2].type == ARM64_OP_IMM:
                target = ins.operands[1].imm + n.operands[2].imm
                if target in slot_vas:
                    hits.append((ins.address, n.address, target))
                break

print("call-site (adrp) hits:", len(hits))
for a, b, t in hits:
    print(f"  adrp@0x{a:x} (off 0x{a-BASE:x}) -> selref 0x{t:x}")
    # find following bl (msgSend) within 12 insns and then find function start
    k = next(i for i, x in enumerate(insns) if x.address == b)
    for n in insns[k:k+14]:
        if n.mnemonic == "bl":
            print(f"    bl @0x{n.address:x} (off 0x{n.address-BASE:x}) -> {n.op_str}")
            break
