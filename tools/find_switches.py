#!/usr/bin/env python3
"""Acha tabelas de salto (switch) no codigo do jogo e gera entradas [[switch]] para o XenonRecomp.
O XenonAnalyse nao achou nenhuma neste jogo; sem tabela, o 'bctr' vira chamada indireta e quebra o fluxo.
Uso: find_switches.py imagem.bin manifest.txt > tabelas.toml     (relatorio em stderr)
"""
import re
import struct
import sys

img = open(sys.argv[1], "rb").read()
manifest = open(sys.argv[2]).read()
BASE = 0x82000000
BCTR = 0x4E800420


def u32(va):
    o = va - BASE
    return struct.unpack(">I", img[o:o + 4])[0] if 0 <= o <= len(img) - 4 else 0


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
    op, rt, ra, rb = fields(w)
    if op in (14, 15, 32, 34, 40, 42, 36):          # addi addis lwz lbz lhz lha
        return rt if op != 36 else None
    if op in (24, 25, 26, 27, 28, 29):               # ori oris xori xoris andi andis
        return ra
    if op == 21 or op == 20:                         # rlwinm rlwimi
        return ra
    if op == 31:
        xo = (w >> 1) & 0x3FF
        if xo in (23, 87, 279, 343, 266, 40, 235, 8, 10, 104, 28, 444, 24, 536, 792, 824):
            return rt if xo in (23, 87, 279, 343, 266, 40, 235, 8, 10, 104) else ra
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


def analyze(a):
    ws = prev_words(a, 40)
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
    if not (op == 31 and ((dw >> 1) & 0x3FF) == 23):
        return None, "definicao de CTR nao e lwzx (op=%d xo=%d)" % (op, (dw >> 1) & 0x3FF)
    before2 = [x for x in ws if x[0] < dadr]
    for base_reg, idx_reg in ((ra, rb), (rb, ra)):
        table = const_of(before2, base_reg)
        di = closest_def(before2, idx_reg)
        if table is None or not di:
            continue
        iw = di[1]
        iop, irs, ira, irb = fields(iw)
        if not (iop == 21 and ((iw >> 11) & 31) == 2 and ((iw >> 6) & 31) == 0 and ((iw >> 1) & 31) == 29):
            continue
        rn = irs                                      # registrador do indice (antes do deslocamento)
        rest = [x for x in before2 if x[0] < di[0]]
        bound = None
        for addr, w in rest + [x for x in before2 if x[0] >= di[0]]:
            if (w >> 26) == 10 and ((w >> 16) & 31) == rn:    # cmplwi crX, rn, K
                bound = (w & 0xFFFF) + 1
                break
        n = bound if bound and bound <= 1024 else 0
        labels = []
        i = 0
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
        if len(labels) < 2:
            continue
        return dict(base=a, r=rn, labels=labels, table=table, bounded=bool(n)), None
    return None, "padrao lwzx: base/indice nao reconhecidos"


def dis(w):
    op, rt, ra, rb = fields(w)
    if w == BCTR: return "bctr"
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
        names = {23: "lwzx", 87: "lbzx", 279: "lhzx", 343: "lhax", 266: "add", 40: "subf", 444: "or", 28: "and", 24: "slw", 536: "srw", 792: "sraw"}
        return "%s r%d,r%d,r%d" % (names.get(xo, "xo%d" % xo), rt, ra, rb)
    return "%08X" % w


found, unmatched = [], []
for lo, hi in code:
    for a in range(lo, hi, 4):
        if u32(a) != BCTR:
            continue
        res, why = analyze(a)
        if res:
            found.append(res)
        else:
            unmatched.append((a, why))

sys.stderr.write("bctr encontrados: %d | tabelas reconhecidas: %d | sem reconhecimento: %d\n" % (len(found) + len(unmatched), len(found), len(unmatched)))
for a, why in unmatched[:60]:
    sys.stderr.write("\n--- bctr em 0x%08X: %s\n" % (a, why))
    for addr, w in reversed(prev_words(a, 14)):
        sys.stderr.write("    %08X: %s\n" % (addr, dis(w)))
for s in found[:5]:
    sys.stderr.write("exemplo: bctr 0x%08X tabela 0x%08X r%d %d entradas%s\n" % (s["base"], s["table"], s["r"], len(s["labels"]), "" if s["bounded"] else " (sem limite)"))

for s in found:
    print("[[switch]]")
    print("base = 0x%08X" % s["base"])
    print("r = %d" % s["r"])
    print("labels = [%s]" % ", ".join("0x%08X" % x for x in s["labels"]))
    print()
