#!/usr/bin/env python3
import sys
from elftools.elf.elffile import ELFFile
from capstone import *
from capstone.arm import ARM_OP_MEM, ARM_REG_PC

path=sys.argv[1]
elf=ELFFile(open(path,'rb'))
dynsym=elf.get_section_by_name('.dynsym')
relplt=elf.get_section_by_name('.rel.plt'); plt=elf.get_section_by_name('.plt')
relocs=list(relplt.iter_relocations()); base=plt['sh_addr']
plt_name={base+20+i*12:dynsym.get_symbol(r['r_info_sym']).name for i,r in enumerate(relocs)}
secs=[(s['sh_addr'],s['sh_size'],s.data()) for s in elf.iter_sections()
      if s['sh_addr'] and s.header['sh_type']=='SHT_PROGBITS']
def rw(a):
    for sa,sz,d in secs:
        if sa<=a<sa+sz: return int.from_bytes(d[a-sa:a-sa+4],'little')
def rstr(a):
    for sa,sz,d in secs:
        if sa<=a<sa+sz:
            o=a-sa; e=d.find(b'\0',o); return d[o:e].decode('latin1','replace')
t=elf.get_section_by_name('.text'); data=t.data(); taddr=t['sh_addr']
md=Cs(CS_ARCH_ARM,CS_MODE_THUMB); md.detail=True
# resync sweep
seq=[]; off=0
while off<len(data):
    got=False
    for ins in md.disasm(data[off:],taddr+off):
        seq.append(ins); got=True; off=ins.address-taddr+ins.size
    if not got: off+=2
idx={ins.address:k for k,ins in enumerate(seq)}
def litaddr(ins):
    for o in ins.operands:
        if o.type==ARM_OP_MEM and o.mem.base==ARM_REG_PC:
            return (ins.address&~3)+4+o.mem.disp
def decode_ioc(v):
    d=(v>>30)&3; sz=(v>>16)&0x3fff; ty=(v>>8)&0xff; nr=v&0xff
    ds={0:'_IO',1:'_IOW',2:'_IOR',3:'_IOWR'}[d]
    c=chr(ty) if 32<=ty<127 else '?'
    return f"{ds}('{c}'/0x{ty:02x}, {nr}, sz={sz})"

target=sys.argv[2] if len(sys.argv)>2 else 'ioctl'
want={a:n for a,n in plt_name.items() if n in (target,'open','mmap')}
seen=set()
for k,ins in enumerate(seq):
    if ins.mnemonic not in('bl','blx') or not ins.op_str.startswith('#'): continue
    n=plt_name.get(int(ins.op_str[1:],0))
    if n!='ioctl': continue
    # back-track r1 literal
    for c in reversed(seq[max(0,k-12):k]):
        d=c.op_str.split(', ')
        if d and d[0]=='r1' and c.mnemonic.startswith('ldr'):
            la=litaddr(c)
            if la is not None:
                w=rw(la)
                print(f"ioctl @0x{ins.address:06x}  req=0x{w:08x}  {decode_ioc(w)}")
            break
        if d and d[0]=='r1' and c.mnemonic in('movs','mov','movw'):
            print(f"ioctl @0x{ins.address:06x}  r1<-{c.mnemonic} {c.op_str}")
            break
