#!/usr/bin/env python3
"""Disassembles Lightroom's compiled Lua 5.1 modules, following what each register holds.

usage: luadis.py Module.lua > Module.txt

Nested functions are named by their position: main/117/0 is the first function inside the 118th function of the module.
a0, a1… are parameters, U0<…> is an upvalue with what it was when captured, and {}@44 is the table made at instruction 44.
"""
import struct,sys
OPS="MOVE LOADK LOADBOOL LOADNIL GETUPVAL GETGLOBAL GETTABLE SETGLOBAL SETUPVAL SETTABLE NEWTABLE SELF ADD SUB MUL DIV MOD POW UNM NOT LEN CONCAT JMP EQ LT LE TEST TESTSET CALL TAILCALL RETURN FORLOOP FORPREP TFORLOOP SETLIST CLOSE CLOSURE VARARG".split()
class R:
    def __init__(s,b): s.b=b; s.p=12
    def u8(s): s.p+=1; return s.b[s.p-1]
    def i(s): s.p+=4; return struct.unpack_from('<i',s.b,s.p-4)[0]
    def u(s): s.p+=4; return struct.unpack_from('<I',s.b,s.p-4)[0]
    def st(s):
        s.p+=8; n=struct.unpack_from('<Q',s.b,s.p-8)[0]
        if n==0: return None
        v=s.b[s.p:s.p+n-1]; s.p+=n; return v.decode('utf8','replace')
def proto(r):
    f={}; f['src']=r.st(); f['l0']=r.u(); f['l1']=r.u()
    f['nups'],f['np'],f['va'],f['ms']=r.u8(),r.u8(),r.u8(),r.u8()
    f['code']=[r.u() for _ in range(r.i())]
    k=[]
    for _ in range(r.i()):
        t=r.u8()
        if t==0:k.append('nil')
        elif t==1:k.append(str(bool(r.u8())).lower())
        elif t==3: r.p+=8; k.append('%g'%struct.unpack_from('<d',r.b,r.p-8)[0])
        elif t==4:k.append(repr(r.st()))
        else: raise Exception('const %d @%x'%(t,r.p))
    f['k']=k
    f['p']=[proto(r) for _ in range(r.i())]
    f['lines']=[r.i() for _ in range(r.i())]
    f['loc']=[(r.st(),r.i(),r.i()) for _ in range(r.i())]
    f['upn']=[r.st() for _ in range(r.i())]
    return f
def dump(f,name,upv,out):
    # upv: descriptive names for upvalues
    out.append(f"\n=== function {name} params={f['np']} ups={[f'{i}:{u}' for i,u in enumerate(upv)]} vararg={f['va']}")
    k=f['k']; reg={i:f'a{i}' for i in range(f['np'])}
    code=f['code']; n=len(code); pc=0; targets=set()
    for i,c in enumerate(code):
        o=c&63
        if o in(22,31,32): targets.add(i+1+((c>>14)-131071))
    def g(x): return reg.get(x,f'r{x}')
    def rk(x): return k[x-256] if x>=256 else g(x)
    skip=0
    while pc<n:
        c=code[pc]; o=c&63; a=(c>>6)&255; C=(c>>14)&511; B=(c>>23)&511; bx=c>>14; sbx=bx-131071
        op=OPS[o]; t='';
        if pc in targets: reg={r:v for r,v in reg.items() if len(v)<60 }
        def s(v): 
            reg[a]=v if len(v)<160 else f'r{a}'
            return f'r{a} = {v}'
        if op=='MOVE': t=s(g(B))
        elif op=='LOADK': t=s(k[bx])
        elif op=='LOADBOOL': t=s(str(bool(B)).lower())+(' ;skip' if C else '')
        elif op=='LOADNIL':
            for q in range(a,B+1): reg[q]='nil'
            t=f'r{a}..r{B} = nil'
        elif op=='GETUPVAL': t=s(f'U{B}<{upv[B] if B<len(upv) else "?"}>')
        elif op=='GETGLOBAL': t=s(k[bx].strip("'"))
        elif op=='GETTABLE':
            q=rk(C); t=s(f"{g(B)}.{q[1:-1]}" if C>=256 and q[0]=="'" else f'{g(B)}[{q}]')
        elif op=='SETGLOBAL': t=f'{k[bx]} := {g(a)}'
        elif op=='SETUPVAL': t=f'U{B}<{upv[B] if B<len(upv) else "?"}> := {g(a)}'
        elif op=='SETTABLE': t=f'{g(a)}[{rk(B)}] := {rk(C)}'
        elif op=='NEWTABLE': t=s(f'{{}}@{pc}')
        elif op=='SELF':
            ob=g(B); q=rk(C); reg[a+1]=ob; reg[a]=f"{ob}:{q.strip(chr(39))}"; t=f'r{a} = {reg[a]}'
        elif op in('ADD','SUB','MUL','DIV','MOD','POW'): t=s(f"({rk(B)} {dict(ADD='+',SUB='-',MUL='*',DIV='/',MOD='%',POW='^')[op]} {rk(C)})")
        elif op in('UNM','NOT','LEN'): t=s(dict(UNM='-',NOT='not ',LEN='#')[op]+g(B))
        elif op=='CONCAT': t=s('..'.join(g(q) for q in range(B,C+1)))
        elif op=='JMP': t=f'goto {pc+1+sbx}'
        elif op in('EQ','LT','LE'): t=f"if {rk(B)} {dict(EQ=('==','~='),LT=('<','>='),LE=('<=','>'))[op][a]} {rk(C)} then skip-next(continue {pc+2}) "; t=t.replace('then skip-next','→ falls to jmp else; ') if 0 else f"if not(({rk(B)} {dict(EQ='==',LT='<',LE='<=')[op]} {rk(C)}) == {bool(a)}) skip next"
        elif op=='TEST': t=f"if {'not ' if not C else ''}{g(a)} do next else skip" if 0 else f"if truthy({g(a)}) ~= {bool(C)} skip next"
        elif op=='TESTSET': t=f"if truthy({g(B)}) ~= {bool(C)} skip next else r{a}={g(B)}"
        elif op in('CALL','TAILCALL'):
            if B==0: ar=f'r{a+1}...'
            else: ar=', '.join(g(q) for q in range(a+1,a+B))
            v=f'{g(a)}({ar})'
            t=(f'r{a}..={C-1 if C else "*"} ' if op=='CALL' else 'return ')+v
            for q in list(reg):
                if q>=a: del reg[q]
            if op=='CALL' and C>=2:
                reg[a]=v if len(v)<120 else f'ret@{pc}'
                for q in range(1,C-1): reg[a+q]=f'ret@{pc}#{q}'
        elif op=='RETURN': t='return '+('r%d...'%a if B==0 else ', '.join(g(q) for q in range(a,a+B-1)))
        elif op=='FORLOOP': t=f'forloop r{a} -> {pc+1+sbx}'
        elif op=='FORPREP': t=f'forprep r{a}={g(a)},{g(a+1)},{g(a+2)} -> {pc+1+sbx}'
        elif op=='TFORLOOP':
            t=f'tforloop {g(a)} vars r{a+3}..{C}'
            for q in range(C): reg[a+3+q]=f'it{pc}_{q}'
        elif op=='SETLIST': t=f'{g(a)}[list] := '+', '.join(g(a+q) for q in range(1,B+1))+f' (B={B})'
        elif op=='CLOSE': t=f'close r{a}'
        elif op=='VARARG': t=s('...')
        elif op=='CLOSURE':
            ch=f['p'][bx]; ups=[]
            for q in range(ch['nups']):
                d=code[pc+1+q]
                if d&63==0: ups.append(g(d>>23)[:50] if g(d>>23)!=f'r{d>>23}' else f'{name}.r{d>>23}')
                else: ups.append(upv[d>>23] if (d>>23)<len(upv) else '?')
            cn=f'{name}/{bx}'; t=s(f'FN[{cn}]'); ch['_n']=(cn,ups); skip=ch['nups']
        out.append(f"{pc:5d}{'>' if pc in targets else ' '} {op:9s} {t}")
        pc+=1+skip; skip=0
    for i,ch in enumerate(f['p']):
        cn,ups=ch.get('_n',(f'{name}/{i}',[])); dump(ch,cn,ups,out)
r=R(open(sys.argv[1],'rb').read()); out=[]; dump(proto(r),'main',[],out); print('\n'.join(out))
