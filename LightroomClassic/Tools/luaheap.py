#!/usr/bin/env python3
"""Prints the Lua tables in a snapshot that have a key.

usage: luaheap.py <snapshot> <key> [other keys to print, or all the simple ones if none are given]

Run "tables <snapshot>" first. A value that's another table is printed as an address, and a key such as
_crSettings.ProcessVersion goes into it. Memory that was already freed can show up too, so expect some odd tables.
"""
import array, bisect, mmap, struct, sys


class Heap:
    def __init__(s,p):
        s.f=open(p+'.bin','rb'); s.m=mmap.mmap(s.f.fileno(),0,prot=mmap.PROT_READ)
        s.r=sorted((int(a,16),int(z,16),int(o,16)) for a,z,o,_ in (l.split() for l in open(p+'.idx')))
        s.ra=[x[0] for x in s.r]; s.ro=sorted((o,z,a) for a,z,o in s.r); s.roo=[x[0] for x in s.ro]
        t=array.array('Q'); t.frombytes(open(p+'.tab','rb').read()); s.tn=t[0::3]; s.tt=t[1::3]; s.tc=t[2::3]
    def off(s,a):
        i=bisect.bisect_right(s.ra,a)-1
        if i>=0 and a<s.r[i][0]+s.r[i][1]: return s.r[i][2]+a-s.r[i][0]
    def addr(s,o): i=bisect.bisect_right(s.roo,o)-1; return s.ro[i][2]+o-s.ro[i][0]
    def rd(s,a,n):
        o=s.off(a); return None if o is None else s.m[o:o+n]
    def u64(s,a): b=s.rd(a,8); return struct.unpack('<Q',b)[0] if b and len(b)==8 else None
    def str(s,a):
        h=s.rd(a,24)
        if not h or h[8]!=4: return None
        n=struct.unpack('<Q',h[16:])[0]
        return s.rd(a+24,n).decode('utf8','replace') if n<1<<24 else None
    def findstr(s,t):
        b=t.encode()+b'\0'; o=-1; out=[]
        while (o:=s.m.find(b,o+1))>=0:
            if o>=24 and s.m[o-16]==4 and struct.unpack('<Q',s.m[o-8:o])[0]==len(b)-1: out.append(s.addr(o-24))
        return out
    def refs(s,p):
        b=struct.pack('<Q',p); o=-1; out=[]
        while (o:=s.m.find(b,o+1))>=0:
            if o%8==0: out.append(s.addr(o))
        return out
    def val(s,v,t):
        if t==0:return None
        if t==1:return bool(v&0xffffffff)
        if t==3:return struct.unpack('<d',struct.pack('<Q',v))[0]
        if t==4:return s.str(v)
        return ({2:'light',5:'table',6:'func',7:'udata',8:'thread'}.get(t,'t%d'%t),hex(v))
    def tv(s,a):
        b=s.rd(a,12); 
        return s.val(*struct.unpack('<Qi',b)) if b else '??'
    def tabofnode(s,n):
        out=[];i=bisect.bisect_right(s.tn,n)-1
        while i>=0 and s.tn[i]>n-40*(1<<20) and len(out)<5:
            if (n-s.tn[i])%40==0 and n<s.tn[i]+40*s.tc[i]: out.append(s.tt[i])
            i-=1
            if n-s.tn[i]>40*70000: break
        return out
    def table(s,a):
        h=s.rd(a,64)
        if not h or h[8]!=5: return None
        d={};mt,ar,nd=struct.unpack('<QQQ',h[16:40]);sa=struct.unpack('<i',h[56:60])[0]
        for i in range(min(sa,4000)):
            v=s.tv(ar+16*i)
            if v is not None:d[i+1]=v
        b=s.rd(nd,40<<h[11]) or b''
        for i in range(len(b)//40):
            v,t,_,k,kt,_=struct.unpack('<QiiQii',b[i*40:i*40+32])
            if t!=0: d[s.val(k,kt)]=s.val(v,t)
        d['__mt']=hex(mt); return d
    def tabswithkey(s,key):
        out=[]
        for q in s.findstr(key):
            for r in s.refs(q):
                kt=s.rd(r+8,4)
                if kt and struct.unpack('<i',kt)[0]==4:
                    vt=struct.unpack('<i',s.rd(r-8,4))[0]
                    for t in s.tabofnode(r-16): out.append((t,s.tv(r-16)))
        return out


def look(heap, table, path):
    for key in path.split('.'):
        if not isinstance(table, dict): return None
        value = table.get(key)
        table = heap.table(int(value[1], 16)) if isinstance(value, tuple) and value[0] == 'table' else value
    return {k: v for k, v in table.items() if k != '__mt'} if isinstance(table, dict) else table


if __name__ == '__main__':
    if len(sys.argv) < 3: raise SystemExit(__doc__)
    heap = Heap(sys.argv[1])
    seen = set()
    for address, _ in heap.tabswithkey(sys.argv[2]):
        if address in seen: continue
        seen.add(address)
        table = heap.table(address)
        if not table or sys.argv[2] not in table: continue
        print('table %#x, %d keys' % (address, len(table) - 1))
        for path in sys.argv[3:] or sorted((k for k, v in table.items() if isinstance(k, str) and k != '__mt' and not isinstance(v, tuple))):
            print('    %s = %s' % (path, str(look(heap, table, path))[:300]))
