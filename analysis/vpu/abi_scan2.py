#!/usr/bin/env python3
"""Robust Thumb sweep: recover open()/ioctl() call sites + ioctl request consts.
Resyncs across data/literal pools. Back-tracks r1 (ioctl request) and r0 (open path)."""
import sys
from elftools.elf.elffile import ELFFile
from capstone import Cs, CS_ARCH_ARM, CS_MODE_THUMB

path = sys.argv[1]
elf = ELFFile(open(path,'rb'))
dynsym = elf.get_section_by_name('.dynsym')
relplt = elf.get_section_by_name('.rel.plt')
plt = elf.get_section_by_name('.plt')

# map PLT stub addr -> imported name (ARM PLT: 20-byte header + 12-byte stubs)
relocs = list(relplt.iter_relocations())
plt_name = {}
base = plt['sh_addr']
for i,r in enumerate(relocs):
    plt_name[base + 20 + i*12] = dynsym.get_symbol(r['r_info_sym']).name

want = {a:n for a,n in plt_name.items() if n in ('ioctl','open','open64','mmap','mmap64','munmap','close')}

# strings table for resolving open() path args (rodata)
strmap={}
for sn in ('.rodata','.data.rel.ro','.data'):
    s=elf.get_section_by_name(sn)
    if not s: continue
    d=s.data(); a0=s['sh_addr']; cur=a0; buf=b''
    for i,b in enumerate(d):
        if b==0:
            if len(buf)>=2 and all(32<=c<127 for c in buf): strmap[cur]=buf.decode('latin1')
            cur=a0+i+1; buf=b''
        else: buf+=bytes([b])

text = elf.get_section_by_name('.text'); data=text.data(); taddr=text['sh_addr']
md = Cs(CS_ARCH_ARM, CS_MODE_THUMB)

# resync sweep -> ordered list of insns
insns=[]
off=0
while off < len(data):
    got=False
    for ins in md.disasm(data[off:], taddr+off):
        insns.append(ins); got=True
        off = ins.address - taddr + ins.size
    if not got:
        off += 2
seq = insns
idxByAddr={ins.address:k for k,ins in enumerate(seq)}

def read_word(addr):
    # read 4 bytes from any progbits section at addr (literal pools live in .text)
    for s in elf.iter_sections():
        try:
            sa=s['sh_addr']; sz=s['sh_size']
        except Exception: continue
        if sa and sa<=addr<sa+sz and s.header['sh_type']=='PROGBITS':
            d=s.data(); o=addr-sa
            return int.from_bytes(d[o:o+4],'little')
    return None

def litval(ins):
    """resolve `ldr rX, [pc, #imm]` -> literal word value."""
    if not ins.mnemonic.startswith('ldr'): return None
    if '[pc,' not in ins.op_str and '[pc]' not in ins.op_str: return None
    # capstone often resolves to ldr rX, #0xADDR (the literal address)
    parts=ins.op_str.split(', ',1)
    rest=parts[1]
    import re
    m=re.search(r'#(0x[0-9a-fA-F]+|\d+)',rest)
    if not m: return None
    pool=int(m.group(1),0)
    return read_word(pool), pool

print(f"# {path}: {len(seq)} insns swept; PLT targets:")
for a,n in sorted(want.items()): print(f"#   0x{a:06x} {n}")
print()

for k,ins in enumerate(seq):
    if ins.mnemonic not in ('bl','blx'): continue
    if not ins.op_str.startswith('#'): continue
    tgt=int(ins.op_str[1:],0)
    n=want.get(tgt)
    if not n: continue
    ctx=seq[max(0,k-16):k]
    reg = 'r1' if n=='ioctl' else ('r0' if n in ('open','open64') else 'r0')
    info=None
    for c in reversed(ctx):
        d=c.op_str.split(', ')
        if not d: continue
        if d[0]!=reg: continue
        if c.mnemonic in ('movs','mov','movw','mvn','movt'):
            info=f"{c.mnemonic} {c.op_str}"
        elif c.mnemonic.startswith('ldr'):
            lv=litval(c)
            if lv and lv[0] is not None:
                w=lv[0]
                s=strmap.get(w)
                info=f"ldr {c.op_str} -> word=0x{w:08x}" + (f" str={s!r}" if s else "")
            else:
                info=f"ldr {c.op_str}"
        else:
            info=f"{c.mnemonic} {c.op_str}"
        break
    print(f"0x{ins.address:06x}  {n:6s}  [{reg}] {info}")
