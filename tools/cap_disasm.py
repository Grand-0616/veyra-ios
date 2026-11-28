import struct, sys
from capstone import *
from capstone.arm64 import *

BIN = r"C:\Users\XHW\AppData\Local\Temp\ips-bin\Veyra.bin"
data = open(BIN, "rb").read()
assert data[:4] == b"\xcf\xfa\xed\xfe"
off = 0
ncmds = struct.unpack_from("<I", data, 16)[0]
sizeofcmds = struct.unpack_from("<I", data, 20)[0]
segs = []
p = 32
for _ in range(ncmds):
    cmd, cmdsize = struct.unpack_from("<II", data, p)
    if cmd == 0x19:  # LC_SEGMENT_64
        name = data[p+8:p+24].rstrip(b"\0").decode()
        vmaddr, vmsize, fileoff, filesize = struct.unpack_from("<QQQQ", data, p+24)
        segs.append((name, vmaddr, vmsize, fileoff, filesize))
    p += cmdsize

def va2off(va):
    for name, vmaddr, vmsize, fileoff, filesize in segs:
        if vmaddr <= va < vmaddr + filesize:
            return fileoff + (va - vmaddr)
    return None

def read_cstr(va, maxlen=200):
    o = va2off(va)
    if o is None: return None
    end = data.find(b"\0", o, o+maxlen)
    if end < 0: return None
    return data[o:end].decode("utf-8", "replace")

md = Cs(CS_ARCH_ARM64, CS_MODE_LITTLE_ENDIAN)
md.detail = True

BASE = 0x100000000

def func_start(off_target):
    # scan backwards for prologue: stp x29, x30 or pacibsp within 64KB window
    start = max(0, off_target - 0x4000)
    last = None
    for i in range(off_target - 4, start, -4):
        w = struct.unpack_from("<I", data, i)[0]
        # stp x29, x30, [sp, #-imm]! : FD 7B BF A9 range family
        if (w & 0xFFE0FFFF) == 0xA9BF7BFD or (w & 0xFFC0FFFF) == 0xA9007BFD or w == 0xD503231F:  # pacibsp
            # candidate; verify forward until target no fallthrough gaps would be complex; take nearest
            return i
    return None

def analyze(target_off, label):
    va = BASE + target_off
    print(f"\n=== {label}: off 0x{target_off:x} va 0x{va:x} ===")
    fs = func_start(target_off)
    if fs is None:
        print("no prologue found"); return
    print(f"func start ~ off 0x{fs:x} (va 0x{BASE+fs:x})")
    code = data[fs: target_off + 0x40]
    adrp = {}
    out = []
    for ins in md.disasm(code, BASE + fs):
        line = f"  0x{ins.address:x}: {ins.mnemonic} {ins.op_str}"
        if ins.mnemonic == "adrp":
            for op in ins.operands:
                if op.type == ARM64_OP_IMM:
                    adrp[ins.reg_name(ins.operands[0].reg)] = op.imm
        elif ins.mnemonic == "add" and len(ins.operands) == 3:
            rd = ins.reg_name(ins.operands[0].reg)
            if rd in adrp and ins.operands[2].type == ARM64_OP_IMM:
                s = read_cstr(adrp[rd] + ins.operands[2].imm)
                if s: line += f"   ; \"{s}\""
        if ins.mnemonic == "bl":
            line += "   ; CALL"
        out.append(line)
        if ins.address > BASE + target_off + 0x30: break
    print("\n".join(out[:400]))

# log3 offsets (new package with icon)
offs = {
 "L3-104676":104676, "L3-242500":242500, "L3-75945":75945, "L3-107477":107477, "L3-76945":76945,
 "L2-127544":127544, "L2-267876":267876, "L2-98973":98973, "L2-729773":729773,
}
for k, v in offs.items():
    analyze(v, k)
