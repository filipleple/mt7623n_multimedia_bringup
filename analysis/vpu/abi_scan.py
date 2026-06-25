#!/usr/bin/env python3
"""Scan an ARM ELF .so for the /dev/devmap ioctl ABI.

Finds PLT stubs for open/ioctl/mmap/close (via .rel.plt), then walks the text
disassembly for `bl <stub>` sites and back-tracks the register that holds the
ioctl request number (r1) so we recover the ioctl command constants.
"""
import sys, collections
from elftools.elf.elffile import ELFFile
from capstone import Cs, CS_ARCH_ARM, CS_MODE_ARM, CS_MODE_THUMB

path = sys.argv[1]
f = open(path, 'rb')
elf = ELFFile(f)

# --- gather dynamic symbol names by index ---
dynsym = elf.get_section_by_name('.dynsym')
def symname(i):
    return dynsym.get_symbol(i).name

# --- map PLT entry addr -> imported function name, via .rel.plt + .plt layout ---
# ARM PLT: each entry is 12 bytes; entry N corresponds to rel.plt reloc N.
relplt = elf.get_section_by_name('.rel.plt') or elf.get_section_by_name('.rela.plt')
plt = elf.get_section_by_name('.plt')
got_to_name = {}
plt_addr_to_name = {}
if relplt is not None:
    for n, reloc in enumerate(relplt.iter_relocations()):
        symidx = reloc['r_info_sym']
        nm = symname(symidx)
        got_to_name[reloc['r_offset']] = nm
    # PLT first entry is a 20-byte header (PLT0), then 12-byte stubs
    if plt is not None:
        base = plt['sh_addr']
        # header size 20, then 12 each — entry i (0-based) -> reloc i
        for i in range(relplt.num_relocations()):
            stub_addr = base + 20 + i*12
            symidx = list(relplt.iter_relocations())[i]['r_info_sym']
            plt_addr_to_name[stub_addr] = symname(symidx)

# --- load .text + read-only data for disasm and string lookup ---
text = elf.get_section_by_name('.text')
tdata = text.data(); taddr = text['sh_addr']

# build address->string map for rodata-ish sections
strmap = {}
for sname in ['.rodata', '.data.rel.ro', '.data', '.dynstr']:
    s = elf.get_section_by_name(sname)
    if not s: continue
    d = s.data(); a = s['sh_addr']
    cur = a; buf = b''
    for i,b in enumerate(d):
        if b==0:
            if buf and all(32<=c<127 for c in buf):
                strmap[cur] = buf.decode('latin1')
            cur = a+i+1; buf=b''
        else:
            buf+=bytes([b])

md = Cs(CS_ARCH_ARM, CS_MODE_THUMB)
md.detail = False

insns = list(md.disasm(tdata, taddr))
by_addr = {ins.address: idx for idx,ins in enumerate(insns)}

targets = {a:n for a,n in plt_addr_to_name.items() if n in ('ioctl','open','open64','mmap','mmap64','close','munmap')}
print("# PLT stubs of interest:")
for a,n in sorted(targets.items()):
    print(f"  0x{a:06x} {n}")
print()

def resolve_pc_ldr(idx):
    """If insn at idx is ldr rX,[pc,#imm] -> return loaded word (literal pool)."""
    ins = insns[idx]
    return None

# scan for bl/blx to targets
for idx,ins in enumerate(insns):
    if ins.mnemonic not in ('bl','blx'): continue
    op = ins.op_str.strip()
    if not op.startswith('#'): continue
    try: tgt = int(op[1:],0)
    except: continue
    name = targets.get(tgt)
    if not name: continue
    # back-track up to 12 insns for the relevant register
    ctx = insns[max(0,idx-14):idx]
    # for ioctl: r0=fd, r1=request, r2=arg ; for open: r0=path
    want = 'r1' if name=='ioctl' else ('r0' if name in ('open','open64') else None)
    found = None
    pathstr = None
    for c in reversed(ctx):
        toks = c.op_str.split(', ')
        if not toks: continue
        dst = toks[0]
        if name in ('open','open64') and dst=='r0':
            # look for adr/ldr loading a string pointer
            if c.mnemonic in ('ldr','adr','add','movw','mov') :
                found = (c.address, c.mnemonic, c.op_str)
                break
        if name=='ioctl' and dst=='r1':
            if c.mnemonic in ('mov','movw','movs','ldr','mvn'):
                found=(c.address,c.mnemonic,c.op_str)
                break
    print(f"call 0x{ins.address:06x} -> {name}()   ; {found}")
