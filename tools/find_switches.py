#!/usr/bin/env python3
"""Acha tabelas de salto (switch) no codigo do jogo e gera entradas [[switch]] para o XenonRecomp.
O XenonAnalyse nao achou nenhuma neste jogo; sem tabela, o 'bctr' vira chamada indireta e quebra o fluxo.
Padroes reconhecidos:
  1) tabela absoluta:  cmplwi; lis/addi (tabela); slwi; lwzx; mtctr; bctr
  2) tabela de deslocamentos: cmplwi; lis/addi (tabela); lbzx/lhzx; lis/addi (base); add; mtctr; bctr
Uso: find_switches.py imagem.bin manifest.txt > tabelas.toml     (relatorio em stderr)
"""
import re
import struct
import sys

img = open(sys.argv[1], "rb").read()
manifest = open(sys.argv[2]).read()
BASE = 0x82000000
BCTR = 0x4E800420
NOP = 0x60000000


def u32(va):
    o = va - BASE
    return struct.unpack(">I", img[o:o + 4])[0] if 0 <= o <= len(img) - 4 else 0


def u8(va):
    o = va - BASE
    return img[o] if 0 <= o < len(img) else 0


def u16(va):
    o = va - BASE
    return struct.unpack(">H", img[o:o + 2])[0] if 0 <= o <= len(img) - 2 else 0


secs = [(n, int(va, 16), int(sz, 16), int(fl))
        for n, va, sz, fl in re.findall(r"section (\S*) va=0x([0-9A-Fa-f]+) size=0x([0-9A-Fa-f]+) flags=(\d+)", manifest)]
code = [(va, va + sz) for n, va, sz, fl in secs if fl & 2]


def in_code(a):
    return a % 4 == 0 and any(lo <= a < hi for lo, hi in code)


def sext16(x):
    return x - 0x10000 if x & 0x8000 else x


def fields(w):
    return (w >> 26), (w >> 21) & 31, (w >> 16) & 31, (w >> 11) & 31


def dest_of(w):
    """registrador escrito por uma instrucao conhecida (ou None)"""
    if w == NOP:
        return None
    op, rt, ra, rb = fields(w)
    if op in (14, 15, 32, 34, 40, 42):               # addi addis lwz lbz lhz lha
        return rt
    if op in (24, 25, 26, 27, 28, 29):               # ori oris xori xoris andi andis
        return ra
    if op == 21 or op == 20:                         # rlwinm rlwimi
        return ra
    if op == 31:
        xo = (w >> 1) & 0x3FF
        if xo in (23, 87, 279, 343, 266, 40, 235, 8, 10, 104):
            return rt
        if xo in (28, 444, 24, 536, 792, 824, 954, 922):
            return ra
    return None


def prev_words(a, n):
    return [(a - 4 * i, u32(a - 4 * i)) for i in range(1, n + 1)]


def closest_def(ws, reg):
    for addr, w in ws:
        if dest_of(w) == reg:
            return addr, w
    return None


def const_of(ws, reg):
    """valor constante (lis+addi / lis+ori) carregado em reg, procurando para tras em ws"""
    d = closest_def(ws, reg)
    if not d:
        return None
    addr, w = d
    op, rt, ra, rb = fields(w)
    rest = [x for x in ws if x[0] < addr]
    if op == 14:                                     # addi reg, ra, lo
        lo = sext16(w & 0xFFFF)
        if ra == 0:
            return lo
        base = const_of(rest, ra)
        return None if base is None else (base + lo) & 0xFFFFFFFF
    if op == 15 and ra == 0:                         # lis reg, hi
        return (w & 0xFFFF) << 16
    if op == 24:                                     # ori reg, rs, lo
        base = const_of(rest, rt)
        return None if base is None else base | (w & 0xFFFF)
    return None


def find_bound(ws, rn):
    for addr, w in ws:
        if (w >> 26) == 10 and ((w >> 16) & 31) == rn:    # cmplwi crX, rn, K
            return (w & 0xFFFF) + 1
    return 0


def analyze(a):
    ws = prev_words(a, 48)
    mt = None
    for addr, w in ws[:14]:
        if (w & 0xFC1FFFFF) == 0x7C0903A6:
            mt = (addr, (w >> 21) & 31)
            break
    if not mt:
        return None, "sem mtctr proximo"
    mt_addr, rs = mt
    before = [x for x in ws if x[0] < mt_addr]
    d = closest_def(before, rs)
    if not d:
        return None, "definicao de CTR nao encontrada"
    dadr, dw = d
    op, rt, ra, rb = fields(dw)
    xo = (dw >> 1) & 0x3FF
    before2 = [x for x in ws if x[0] < dadr]

    # ---- padrao 1: tabela absoluta (lwzx)
    if op == 31 and xo == 23:
        for base_reg, idx_reg in ((ra, rb), (rb, ra)):
            table = const_of(before2, base_reg)
            di = closest_def(before2, idx_reg)
            if table is None or not di:
                continue
            iw = di[1]
            iop, irs, ira, irb = fields(iw)
            if not (iop == 21 and ((iw >> 11) & 31) == 2 and ((iw >> 6) & 31) == 0 and ((iw >> 1) & 31) == 29):
                continue
            rn = irs
            bound = find_bound(before2, rn)
            n = bound if 0 < bound <= 1024 else 0
            labels, i = [], 0
            while True:
                if n and i >= n:
                    break
                t = u32(table + 4 * i)
                if not in_code(t):
                    break
                labels.append(t)
                i += 1
                if not n and i >= 256:
                    break
            if len(labels) >= 2:
                return dict(base=a, r=rn, labels=labels, table=table, bounded=bool(n), kind="abs"), None
        return None, "padrao lwzx: base/indice nao reconhecidos"

    # ---- padrao 2: tabela de deslocamentos (lbzx/lhzx) + base + add
    if op == 31 and xo == 266:
        for off_reg, base_reg in ((ra, rb), (rb, ra)):
            d2 = closest_def(before2, off_reg)
            if not d2:
                continue
            lw = d2[1]
            lop, lrt, lra, lrb = fields(lw)
            lxo = (lw >> 1) & 0x3FF
            if not (lop == 31 and lxo in (87, 279)):
                continue
            esz = 1 if lxo == 87 else 2
            base = const_of(before2, base_reg)
            if base is None:
                continue
            before3 = [x for x in ws if x[0] < d2[0]]
            for tab_reg, idx_reg in ((lra, lrb), (lrb, lra)):
                table = const_of(before3, tab_reg)
                if table is None:
                    continue
                rn = idx_reg
                bound = find_bound(before3, rn)
                if not (0 < bound <= 512):
                    continue
                offs = [u8(table + i) if esz == 1 else u16(table + 2 * i) for i in range(bound)]
                for mult in (1, 4):
                    tg = [base + o * mult for o in offs]
                    if all(in_code(t) for t in tg):
                        return dict(base=a, r=rn, labels=tg, table=table, bounded=True, kind="off%d*%d" % (esz, mult)), None
                return None, "tabela de deslocamentos sem destinos validos (base 0x%08X)" % base
        return None, "padrao add: deslocamento/base nao reconhecidos"

    return None, "definicao de CTR nao e tabela (op=%d xo=%d)" % (op, xo)


def dis(w):
    op, rt, ra, rb = fields(w)
    if w == BCTR: return "bctr"
    if w == NOP: return "nop"
    if (w & 0xFC1FFFFF) == 0x7C0903A6: return "mtctr r%d" % rt
    if op == 15: return "addis r%d,r%d,0x%X" % (rt, ra, w & 0xFFFF)
    if op == 14: return "addi r%d,r%d,%d" % (rt, ra, sext16(w & 0xFFFF))
    if op == 24: return "ori r%d,r%d,0x%X" % (ra, rt, w & 0xFFFF)
    if op == 10: return "cmplwi cr%d,r%d,%d" % ((w >> 23) & 7, ra, w & 0xFFFF)
    if op == 11: return "cmpwi cr%d,r%d,%d" % ((w >> 23) & 7, ra, sext16(w & 0xFFFF))
    if op == 21: return "rlwinm r%d,r%d,%d,%d,%d" % (ra, rt, rb, (w >> 6) & 31, (w >> 1) & 31)
    if op == 32: return "lwz r%d,%d(r%d)" % (rt, sext16(w & 0xFFFF), ra)
    if op == 34: return "lbz r%d,%d(r%d)" % (rt, sext16(w & 0xFFFF), ra)
    if op == 40: return "lhz r%d,%d(r%d)" % (rt, sext16(w & 0xFFFF), ra)
    if op == 16: return "bc 0x%X,%d,%+d" % (rt, ra, sext16(w & 0xFFFC))
    if op == 18: return "b %+d" % (((w & 0x03FFFFFC) ^ 0x2000000) - 0x2000000)
    if op == 31:
        xo = (w >> 1) & 0x3FF
        names = {23: "lwzx", 87: "lbzx", 279: "lhzx", 343: "lhax", 266: "add", 40: "subf", 444: "or", 28: "and", 24: "slw", 536: "srw", 792: "sraw", 954: "extsb"}
        return "%s r%d,r%d,r%d" % (names.get(xo, "xo%d" % xo), rt, ra, rb)
    return "%08X" % w


found, unmatched, ptrcalls = [], [], 0
for lo, hi in code:
    for a in range(lo, hi, 4):
        if u32(a) != BCTR:
            continue
        res, why = analyze(a)
        if res:
            found.append(res)
        elif why.startswith("definicao de CTR nao e tabela (op=32"):
            ptrcalls += 1                       # chamada indireta por ponteiro (lwz + mtctr + bctr): nao e switch
        else:
            unmatched.append((a, why))

sys.stderr.write("bctr encontrados: %d | tabelas reconhecidas: %d | saltos por ponteiro (ignorados): %d | sem reconhecimento: %d\n"
                 % (len(found) + len(unmatched) + ptrcalls, len(found), ptrcalls, len(unmatched)))
kinds = {}
for s in found:
    kinds[s["kind"]] = kinds.get(s["kind"], 0) + 1
sys.stderr.write("tipos: %s\n" % kinds)
for a, why in unmatched[:40]:
    sys.stderr.write("\n--- bctr em 0x%08X: %s\n" % (a, why))
    for addr, w in reversed(prev_words(a, 16)):
        sys.stderr.write("    %08X: %s\n" % (addr, dis(w)))
for s in found[:4]:
    sys.stderr.write("exemplo: bctr 0x%08X tabela 0x%08X r%d %d entradas (%s)\n" % (s["base"], s["table"], s["r"], len(s["labels"]), s["kind"]))

for s in found:
    print("[[switch]]")
    print("base = 0x%08X" % s["base"])
    print("r = %d" % s["r"])
    print("labels = [%s]" % ", ".join("0x%08X" % x for x in s["labels"]))
    print()
