// gpu_soft.cpp - interpretador do microcodigo Xenos (vertex/pixel) e rasterizador simples para o jogo 2D.
#include "gpu_soft.h"

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstring>

static SoftEnv g_env;
static std::vector<uint32_t> g_ucode[2];
static const int FB_W = 1280, FB_H = 720;
static std::vector<uint8_t> g_fb(FB_W * FB_H * 4, 0);

static const uint32_t R_ALU = 0x4000, R_FETCH = 0x4800, R_BOOL = 0x4900;

void soft_init(const SoftEnv& env) { g_env = env; }
void soft_load_shader(int type, const std::vector<uint32_t>& w) { if (type == 0 || type == 1) g_ucode[type] = w; }
void soft_clear(uint32_t rgba)
{
    for (int i = 0; i < FB_W * FB_H; i++) { g_fb[i * 4] = rgba >> 24; g_fb[i * 4 + 1] = rgba >> 16; g_fb[i * 4 + 2] = rgba >> 8; g_fb[i * 4 + 3] = rgba; }
}
const uint8_t* soft_frame(int* w, int* h) { if (w) *w = FB_W; if (h) *h = FB_H; return g_fb.data(); }

static float rf(uint32_t bits) { float f; memcpy(&f, &bits, 4); return f; }
static uint32_t phys2virt(uint32_t p) { return p < 0x20000000 ? (p | 0xA0000000) : p; }

struct V4 { float v[4] = { 0, 0, 0, 0 }; };

struct Exec
{
    V4 r[64];
    V4 out[16];            // interpoladores (VS) / cores (PS)
    V4 pos;                // oPos (VS)
    bool kill = false;
    bool pred = false;
    float prev_s = 0;
    uint32_t last_stride[96] = {};
    bool is_vs = false;
    uint32_t vindex = 0;
};

// ---------------- texturas ----------------
struct Tex { uint32_t w = 0, h = 0, fmt = 0, endian = 0, base = 0, pitch = 0; bool tiled = false; };

static Tex tex_from_const(int idx)
{
    const uint32_t* t = &g_env.reg[R_FETCH + idx * 6];
    Tex x;
    x.fmt = t[1] & 0x3F; x.endian = (t[1] >> 6) & 3; x.base = (t[1] >> 12) << 12;
    x.w = (t[2] & 0x1FFF) + 1; x.h = ((t[2] >> 13) & 0x1FFF) + 1;
    x.pitch = ((t[0] >> 22) & 0x1FF) * 32; x.tiled = (t[0] >> 31) & 1;
    if (!x.pitch) x.pitch = (x.w + 31) & ~31u;
    return x;
}

// deslocamento (em texels) do enderecamento "tiled" do Xbox 360
static uint32_t tiled_offset_2d(uint32_t x, uint32_t y, uint32_t width, uint32_t log_bpp)
{
    uint32_t aligned = (width + 31) & ~31u;
    uint32_t macro = ((x >> 5) + (y >> 5) * (aligned >> 5)) << (log_bpp + 7);
    uint32_t micro = ((x & 7) + ((y & 6) << 2)) << log_bpp;
    uint32_t offset = macro + ((micro & ~0xFu) << 1) + (micro & 0xF) + ((y & 8) << (3 + log_bpp)) + ((y & 1) << 4);
    return (((offset & ~0x1FFu) << 3) + ((y & 16) << 7) + ((offset & 0x1C0) << 2) + (((((y & 8) >> 3) + (x >> 3)) & 3) << 6) + (offset & 0x3F)) >> log_bpp;
}

static void rgb565(uint16_t c, float* o) { o[0] = ((c >> 11) & 31) / 31.f; o[1] = ((c >> 5) & 63) / 63.f; o[2] = (c & 31) / 31.f; }

// le um texel como RGBA float
static void texel(const Tex& t, int x, int y, float* o)
{
    x = std::min<int>(std::max(x, 0), (int)t.w - 1);
    y = std::min<int>(std::max(y, 0), (int)t.h - 1);
    uint32_t base = phys2virt(t.base);
    o[0] = o[1] = o[2] = 0; o[3] = 1;
    switch (t.fmt)
    {
    case 6: case 14:   // 8_8_8_8 (ARGB na ordem de memoria)
    {
        uint32_t off = t.tiled ? tiled_offset_2d(x, y, t.pitch, 2) : (uint32_t)y * t.pitch + x;
        uint32_t w = g_env.rd32(base + off * 4);
        o[0] = ((w >> 16) & 255) / 255.f; o[1] = ((w >> 8) & 255) / 255.f; o[2] = (w & 255) / 255.f; o[3] = (w >> 24) / 255.f;
        break;
    }
    case 2: case 8: case 9:   // 8 bits
    {
        uint32_t off = t.tiled ? tiled_offset_2d(x, y, t.pitch, 0) : (uint32_t)y * t.pitch + x;
        float v = g_env.rd8(base + off) / 255.f;
        o[0] = o[1] = o[2] = v; o[3] = (t.fmt == 2) ? 1.f : v;
        break;
    }
    case 4:   // 5_6_5
    {
        uint32_t off = t.tiled ? tiled_offset_2d(x, y, t.pitch, 1) : (uint32_t)y * t.pitch + x;
        rgb565(g_env.rd16(base + off * 2), o);
        break;
    }
    case 18: case 19: case 20: case 49:   // DXT1 / DXT2-3 / DXT4-5 (blocos de 4x4)
    {
        bool dxt1 = (t.fmt == 18);
        uint32_t bw = (t.w + 3) / 4, bx = x / 4, by = y / 4;
        uint32_t bpb = dxt1 ? 8 : 16;
        uint32_t pitch_blocks = ((t.pitch + 3) / 4);
        uint32_t boff = t.tiled ? tiled_offset_2d(bx, by, pitch_blocks, dxt1 ? 3 : 4) : by * pitch_blocks + bx;
        (void)bw;
        uint32_t a = base + boff * bpb;
        uint32_t cdat = a + (dxt1 ? 0 : 8);
        uint16_t c0 = g_env.rd16(cdat), c1 = g_env.rd16(cdat + 2);
        uint32_t bits = g_env.rd32(cdat + 4);
        float col[4][4];
        rgb565(c0, col[0]); rgb565(c1, col[1]);
        col[0][3] = col[1][3] = col[2][3] = col[3][3] = 1;
        if (c0 > c1 || !dxt1) for (int k = 0; k < 3; k++) { col[2][k] = (2 * col[0][k] + col[1][k]) / 3; col[3][k] = (col[0][k] + 2 * col[1][k]) / 3; }
        else { for (int k = 0; k < 3; k++) { col[2][k] = (col[0][k] + col[1][k]) / 2; col[3][k] = 0; } col[3][3] = 0; }
        int px = x & 3, py = y & 3;
        // os indices vem em bytes por linha; o bit mais baixo e o pixel da esquerda
        uint32_t row = (bits >> (24 - 8 * py)) & 0xFF;
        int idx = (row >> (2 * px)) & 3;
        for (int k = 0; k < 4; k++) o[k] = col[idx][k];
        if (t.fmt == 19)
        {
            uint16_t arow = g_env.rd16(a + 2 * py);
            o[3] = (((arow >> (4 * px)) & 15) * 17) / 255.f;
        }
        else if (t.fmt == 20)
        {
            uint8_t a0 = g_env.rd8(a), a1 = g_env.rd8(a + 1);
            uint64_t ab = 0;
            for (int k = 0; k < 6; k++) ab |= (uint64_t)g_env.rd8(a + 2 + k) << (8 * k);
            int ai = (ab >> (3 * (py * 4 + px))) & 7;
            float al[8]; al[0] = a0; al[1] = a1;
            if (a0 > a1) for (int k = 1; k < 7; k++) al[1 + k] = ((7 - k) * a0 + k * a1) / 7.f;
            else { for (int k = 1; k < 5; k++) al[1 + k] = ((5 - k) * a0 + k * a1) / 5.f; al[6] = 0; al[7] = 255; }
            o[3] = al[ai] / 255.f;
        }
        break;
    }
    default: o[0] = 1; o[1] = 0; o[2] = 1; o[3] = 1; break;   // formato nao suportado: magenta
    }
}

static void sample(const Tex& t, float u, float v, float* o)   // coordenadas normalizadas, filtro bilinear
{
    float fx = u * t.w - 0.5f, fy = v * t.h - 0.5f;
    int x0 = (int)floorf(fx), y0 = (int)floorf(fy);
    float ax = fx - x0, ay = fy - y0;
    float c00[4], c10[4], c01[4], c11[4];
    texel(t, x0, y0, c00); texel(t, x0 + 1, y0, c10); texel(t, x0, y0 + 1, c01); texel(t, x0 + 1, y0 + 1, c11);
    for (int k = 0; k < 4; k++)
        o[k] = (c00[k] * (1 - ax) + c10[k] * ax) * (1 - ay) + (c01[k] * (1 - ax) + c11[k] * ax) * ay;
}

// ---------------- busca de vertices ----------------
static void vfetch(const uint32_t* d, Exec& e)
{
    uint32_t src_reg = (d[0] >> 5) & 0x3F, dst_reg = (d[0] >> 12) & 0x3F;
    uint32_t cidx = (d[0] >> 20) & 0x1F, csel = (d[0] >> 25) & 3;
    uint32_t fc = cidx * 3 + csel;
    uint32_t fmt = (d[1] >> 16) & 0x3F, swz = d[1] & 0xFFF;
    uint32_t stride = d[2] & 0xFF, offset = (d[2] >> 8) & 0x7FFFFF;
    if (stride) e.last_stride[fc % 96] = stride; else stride = e.last_stride[fc % 96];
    uint32_t index = (uint32_t)e.r[src_reg & 0x3F].v[0];
    uint32_t c0 = g_env.reg[R_FETCH + fc * 2];
    uint32_t addr = phys2virt(c0 & ~3u) + (index * stride + offset) * 4;
    float comp[4] = { 0, 0, 0, 1 };
    auto f32 = [&](int i) { uint32_t w = g_env.rd32(addr + 4 * i); float f; memcpy(&f, &w, 4); return f; };
    switch (fmt)
    {
    case 36: comp[0] = f32(0); break;
    case 37: comp[0] = f32(0); comp[1] = f32(1); break;
    case 57: comp[0] = f32(0); comp[1] = f32(1); comp[2] = f32(2); break;
    case 38: for (int i = 0; i < 4; i++) comp[i] = f32(i); break;
    case 6: { uint32_t w = g_env.rd32(addr); comp[0] = (w >> 24) / 255.f; comp[1] = ((w >> 16) & 255) / 255.f; comp[2] = ((w >> 8) & 255) / 255.f; comp[3] = (w & 255) / 255.f; break; }
    case 25: { uint32_t w = g_env.rd32(addr); comp[0] = (int16_t)(w >> 16); comp[1] = (int16_t)(w & 0xFFFF); break; }
    default: break;
    }
    V4& d_ = e.r[dst_reg & 0x3F];
    for (int i = 0; i < 4; i++)
    {
        uint32_t s = (swz >> (3 * i)) & 7;
        if (s < 4) d_.v[i] = comp[s]; else if (s == 4) d_.v[i] = 0; else if (s == 5) d_.v[i] = 1;   // 7 = mantem
    }
}

static void tfetch(const uint32_t* d, Exec& e)
{
    uint32_t src_reg = (d[0] >> 5) & 0x3F, dst_reg = (d[0] >> 12) & 0x3F, cidx = (d[0] >> 20) & 0x1F;
    uint32_t ssw = d[0] >> 26, dswz = d[1] & 0xFFF;
    const V4& s = e.r[src_reg & 0x3F];
    float u = s.v[ssw & 3], v = s.v[(ssw >> 2) & 3];
    Tex t = tex_from_const(cidx);
    float c[4] = { 1, 0, 1, 1 };
    if (t.w && t.h && t.base) sample(t, u, v, c);
    V4& dd = e.r[dst_reg & 0x3F];
    for (int i = 0; i < 4; i++)
    {
        uint32_t sw = (dswz >> (3 * i)) & 7;
        if (sw < 4) dd.v[i] = c[sw]; else if (sw == 4) dd.v[i] = 0; else if (sw == 5) dd.v[i] = 1;
    }
}

// ---------------- ALU ----------------
static V4 alu_src(Exec& e, uint32_t reg, bool is_reg, uint32_t swz, bool neg, bool abs_c)
{
    V4 s;
    if (is_reg) s = e.r[reg & 0x3F];
    else
    {
        uint32_t base = R_ALU + (e.is_vs ? 0 : 0x400) + (reg & 0xFF) * 4;
        for (int i = 0; i < 4; i++) s.v[i] = rf(g_env.reg[base + i]);
        if (abs_c) for (int i = 0; i < 4; i++) s.v[i] = fabsf(s.v[i]);
    }
    V4 o;
    for (int i = 0; i < 4; i++)
    {
        float x = s.v[(i + ((swz >> (2 * i)) & 3)) & 3];   // swizzle relativo
        o.v[i] = neg ? -x : x;
    }
    return o;
}

static float satf(float x) { return x < 0 ? 0 : (x > 1 ? 1 : x); }

static void alu(const uint32_t* d, Exec& e)
{
    bool predicated = (d[1] >> 28) & 1, pcond = (d[1] >> 27) & 1;
    if (predicated && e.pred != pcond) return;
    uint32_t vdest = d[0] & 0x3F, sdest = (d[0] >> 8) & 0x3F; bool abs_c = (d[0] >> 7) & 1, exp = (d[0] >> 15) & 1;
    uint32_t vmask = (d[0] >> 16) & 0xF, smask = (d[0] >> 20) & 0xF; bool vclamp = (d[0] >> 24) & 1, sclamp = (d[0] >> 25) & 1;
    uint32_t sopc = (d[0] >> 26) & 0x3F, vopc = (d[2] >> 24) & 0x1F;
    V4 a = alu_src(e, (d[2] >> 16) & 0xFF, (d[2] >> 31) & 1, (d[1] >> 16) & 0xFF, (d[1] >> 26) & 1, abs_c);
    V4 b = alu_src(e, (d[2] >> 8) & 0xFF, (d[2] >> 30) & 1, (d[1] >> 8) & 0xFF, (d[1] >> 25) & 1, abs_c);
    V4 c = alu_src(e, d[2] & 0xFF, (d[2] >> 29) & 1, d[1] & 0xFF, (d[1] >> 24) & 1, abs_c);
    V4 vr;
    auto each = [&](auto fn) { for (int i = 0; i < 4; i++) vr.v[i] = fn(i); };
    switch (vopc)
    {
    case 0: each([&](int i) { return a.v[i] + b.v[i]; }); break;
    case 1: each([&](int i) { return a.v[i] * b.v[i]; }); break;
    case 2: each([&](int i) { return std::max(a.v[i], b.v[i]); }); break;
    case 3: each([&](int i) { return std::min(a.v[i], b.v[i]); }); break;
    case 4: each([&](int i) { return a.v[i] == b.v[i] ? 1.f : 0.f; }); break;
    case 5: each([&](int i) { return a.v[i] > b.v[i] ? 1.f : 0.f; }); break;
    case 6: each([&](int i) { return a.v[i] >= b.v[i] ? 1.f : 0.f; }); break;
    case 7: each([&](int i) { return a.v[i] != b.v[i] ? 1.f : 0.f; }); break;
    case 8: each([&](int i) { return a.v[i] - floorf(a.v[i]); }); break;
    case 9: each([&](int i) { return truncf(a.v[i]); }); break;
    case 10: each([&](int i) { return floorf(a.v[i]); }); break;
    case 11: each([&](int i) { return a.v[i] * b.v[i] + c.v[i]; }); break;
    case 12: each([&](int i) { return a.v[i] == 0 ? b.v[i] : c.v[i]; }); break;
    case 13: each([&](int i) { return a.v[i] >= 0 ? b.v[i] : c.v[i]; }); break;
    case 14: each([&](int i) { return a.v[i] > 0 ? b.v[i] : c.v[i]; }); break;
    case 15: { float s = a.v[0] * b.v[0] + a.v[1] * b.v[1] + a.v[2] * b.v[2] + a.v[3] * b.v[3]; each([&](int) { return s; }); break; }
    case 16: { float s = a.v[0] * b.v[0] + a.v[1] * b.v[1] + a.v[2] * b.v[2]; each([&](int) { return s; }); break; }
    case 17: { float s = a.v[0] * b.v[0] + a.v[1] * b.v[1] + c.v[0]; each([&](int) { return s; }); break; }
    case 19: { float s = std::max(std::max(a.v[0], a.v[1]), std::max(a.v[2], a.v[3])); each([&](int) { return s; }); break; }
    case 20: e.pred = (a.v[3] == 0); vr = V4(); vr.v[0] = vr.v[1] = vr.v[2] = vr.v[3] = e.pred ? 0.f : a.v[0]; break;
    case 21: e.pred = (a.v[3] != 0); break;
    case 22: e.pred = (a.v[3] > 0); break;
    case 23: e.pred = (a.v[3] >= 0); break;
    case 24: if (a.v[0] == b.v[0] || a.v[1] == b.v[1] || a.v[2] == b.v[2] || a.v[3] == b.v[3]) e.kill = true; each([&](int) { return 0.f; }); break;
    case 25: if (a.v[0] > b.v[0] || a.v[1] > b.v[1] || a.v[2] > b.v[2] || a.v[3] > b.v[3]) e.kill = true; each([&](int) { return 0.f; }); break;
    case 26: if (a.v[0] >= b.v[0] || a.v[1] >= b.v[1] || a.v[2] >= b.v[2] || a.v[3] >= b.v[3]) e.kill = true; each([&](int) { return 0.f; }); break;
    case 27: if (a.v[0] != b.v[0] || a.v[1] != b.v[1] || a.v[2] != b.v[2] || a.v[3] != b.v[3]) e.kill = true; each([&](int) { return 0.f; }); break;
    case 28: vr.v[0] = 1; vr.v[1] = a.v[1] * b.v[1]; vr.v[2] = a.v[2]; vr.v[3] = b.v[3]; break;
    default: break;
    }
    // escalar (usa os dois primeiros componentes de src3 ja com swizzle)
    float s = e.prev_s, x = c.v[0], y = c.v[1];
    bool has_s = smask != 0 && sopc != 50;
    switch (sopc)
    {
    case 0: s = x + y; break;
    case 1: s = x + e.prev_s; break;
    case 2: s = x * y; break;
    case 3: s = x * e.prev_s; break;
    case 5: s = std::max(x, y); break;
    case 6: s = std::min(x, y); break;
    case 7: s = x == y; break;
    case 8: s = x > y; break;
    case 9: s = x >= y; break;
    case 10: s = x != y; break;
    case 11: s = x - floorf(x); break;
    case 12: s = truncf(x); break;
    case 13: s = floorf(x); break;
    case 14: s = exp2f(x); break;
    case 15: case 16: s = log2f(x); break;
    case 17: case 18: case 19: s = 1.f / x; break;
    case 20: case 21: case 22: s = 1.f / sqrtf(x); break;
    case 25: s = x - y; break;
    case 26: s = x - e.prev_s; break;
    case 27: e.pred = (x == 0); break;
    case 28: e.pred = (x != 0); break;
    case 29: e.pred = (x > 0); break;
    case 30: e.pred = (x >= 0); break;
    case 40: s = sqrtf(x); break;
    case 48: s = sinf(x); break;
    case 49: s = cosf(x); break;
    default: break;
    }
    e.prev_s = s;
    auto put = [&](uint32_t dest, uint32_t mask, const V4& val, bool clamp)
    {
        V4* tgt;
        if (exp)
        {
            if (e.is_vs) { if (dest == 62) tgt = &e.pos; else if (dest < 16) tgt = &e.out[dest]; else return; }
            else { if (dest < 4) tgt = &e.out[dest]; else return; }
        }
        else tgt = &e.r[dest & 0x3F];
        for (int i = 0; i < 4; i++) if (mask & (1 << i)) tgt->v[i] = clamp ? satf(val.v[i]) : val.v[i];
    };
    if (vmask) put(vdest, vmask, vr, vclamp);
    if (has_s) { V4 sv; sv.v[0] = sv.v[1] = sv.v[2] = sv.v[3] = s; put(sdest, smask, sv, sclamp); }
}

// ---------------- controle de fluxo ----------------
static void run_program(const std::vector<uint32_t>& w, Exec& e)
{
    size_t ncf = (w.size() / 3) * 2;
    for (size_t i = 0; i < ncf; i++)
    {
        uint32_t d0 = w[3 * (i / 2)], d1 = w[3 * (i / 2) + 1], d2 = w[3 * (i / 2) + 2];
        uint64_t cf = (i % 2 == 0) ? (uint64_t(d0) | (uint64_t(d1 & 0xFFFF) << 32)) : (uint64_t(d1 >> 16) | (uint64_t(d2) << 16));
        uint32_t op = (cf >> 44) & 0xF;
        if (op == 0 || op == 12 || op == 15) continue;
        if (op == 1 || op == 2 || op == 3 || op == 4 || op == 5 || op == 6 || op == 13 || op == 14)
        {
            uint32_t addr = cf & 0xFFF, count = (cf >> 12) & 7, seq = (cf >> 16) & 0xFFF;
            bool cond = (cf >> 42) & 1;
            bool run = true;
            if (op == 3 || op == 4) { uint32_t ba = (cf >> 34) & 0xFF; run = (((g_env.reg[R_BOOL + ba / 32] >> (ba % 32)) & 1) == cond); }
            if (op == 5 || op == 6 || op == 13 || op == 14) run = (e.pred == cond);
            if (run)
                for (uint32_t k = 0; k < count; k++)
                {
                    size_t ix = (size_t)(addr + k) * 3;
                    if (ix + 2 >= w.size()) break;
                    const uint32_t* ins = &w[ix];
                    if ((seq >> (2 * k)) & 1)
                    {
                        if ((ins[0] & 0x1F) == 0) vfetch(ins, e); else if ((ins[0] & 0x1F) == 1) tfetch(ins, e);
                    }
                    else alu(ins, e);
                }
            if (op == 2 || op == 4 || op == 6 || op == 14) return;
            continue;
        }
        // loops/chamadas/saltos: nao suportados ainda
    }
}

// ---------------- rasterizacao ----------------
struct Vtx { float x, y, z; V4 o[16]; };

static Vtx run_vs(uint32_t index)
{
    Exec e; e.is_vs = true;
    e.r[0].v[0] = (float)index;
    run_program(g_ucode[0], e);
    Vtx v; v.x = e.pos.v[0]; v.y = e.pos.v[1]; v.z = e.pos.v[2];
    float w = e.pos.v[3];
    uint32_t vte = g_env.reg[0x2206];
    float x = e.pos.v[0], y = e.pos.v[1];
    if (!(vte & 0x100)) { float k = (vte & 0x400) ? w : (w != 0 ? 1.f / w : 1.f); x *= k; y *= k; }
    const uint32_t* vp = &g_env.reg[0x210F];
    if (vte & 1) x *= rf(vp[0]);
    if (vte & 2) x += rf(vp[1]);
    if (vte & 4) y *= rf(vp[2]);
    if (vte & 8) y += rf(vp[3]);
    // supercoleta (MSAA): a superficie de 640x360 com 4x equivale a 1280x720 na tela
    uint32_t surf = g_env.reg[0x2000], msaa = (surf >> 16) & 3;
    float sx = (msaa == 2) ? 2.f : 1.f, sy = (msaa >= 1) ? 2.f : 1.f;
    v.x = (x + (vte & 0x100 ? 0.5f : 0.f)) * sx; v.y = (y + (vte & 0x100 ? 0.5f : 0.f)) * sy;
    for (int i = 0; i < 16; i++) v.o[i] = e.out[i];
    return v;
}

static float blend_factor(uint32_t f, const float* s, const float* d, int ch)
{
    switch (f)
    {
    case 0: return 0; case 1: return 1;
    case 4: return s[ch]; case 5: return 1 - s[ch];
    case 6: return s[3]; case 7: return 1 - s[3];
    case 8: return d[ch]; case 9: return 1 - d[ch];
    case 10: return d[3]; case 11: return 1 - d[3];
    default: return 1;
    }
}

static void raster_tri(const Vtx& a, const Vtx& b, const Vtx& c)
{
    float minx = std::min({ a.x, b.x, c.x }), maxx = std::max({ a.x, b.x, c.x });
    float miny = std::min({ a.y, b.y, c.y }), maxy = std::max({ a.y, b.y, c.y });
    int x0 = std::max(0, (int)floorf(minx)), x1 = std::min(FB_W - 1, (int)ceilf(maxx));
    int y0 = std::max(0, (int)floorf(miny)), y1 = std::min(FB_H - 1, (int)ceilf(maxy));
    float area = (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x);
    if (fabsf(area) < 1e-6f) return;
    uint32_t mask = g_env.reg[0x2104] & 0xF, blend = g_env.reg[0x2201];
    uint32_t csrc = blend & 31, cdst = (blend >> 8) & 31;
    bool do_blend = !(csrc == 1 && cdst == 0);
    for (int y = y0; y <= y1; y++)
        for (int x = x0; x <= x1; x++)
        {
            float px = x + 0.5f, py = y + 0.5f;
            float w0 = ((b.x - px) * (c.y - py) - (b.y - py) * (c.x - px)) / area;
            float w1 = ((c.x - px) * (a.y - py) - (c.y - py) * (a.x - px)) / area;
            float w2 = 1 - w0 - w1;
            if (w0 < -1e-5f || w1 < -1e-5f || w2 < -1e-5f) continue;
            Exec e; e.is_vs = false;
            for (int i = 0; i < 16; i++) for (int k = 0; k < 4; k++) e.r[i].v[k] = a.o[i].v[k] * w0 + b.o[i].v[k] * w1 + c.o[i].v[k] * w2;
            if (!g_ucode[1].empty()) run_program(g_ucode[1], e);
            if (e.kill) continue;
            float* s = e.out[0].v;
            uint8_t* dst = &g_fb[((size_t)y * FB_W + x) * 4];
            float d[4] = { dst[0] / 255.f, dst[1] / 255.f, dst[2] / 255.f, dst[3] / 255.f };
            float o[4];
            for (int k = 0; k < 4; k++)
            {
                float v = s[k];
                if (do_blend) { float fs = blend_factor(csrc, s, d, k), fd = blend_factor(cdst, s, d, k); v = s[k] * fs + d[k] * fd; }
                o[k] = satf(v);
            }
            for (int k = 0; k < 4; k++) if (mask & (1 << k)) dst[k] = (uint8_t)(o[k] * 255.f + 0.5f);
        }
}

void soft_draw(uint32_t prim, uint32_t count, const std::vector<uint32_t>& indices)
{
    if (g_ucode[0].empty() || count == 0 || count > 65536) return;
    auto idx = [&](uint32_t i) { return indices.empty() ? i : (i < indices.size() ? indices[i] : 0u); };
    switch (prim)
    {
    case 4:   // lista de triangulos
        for (uint32_t i = 0; i + 2 < count; i += 3) raster_tri(run_vs(idx(i)), run_vs(idx(i + 1)), run_vs(idx(i + 2)));
        break;
    case 5:   // leque
        for (uint32_t i = 1; i + 1 < count; i++) raster_tri(run_vs(idx(0)), run_vs(idx(i)), run_vs(idx(i + 1)));
        break;
    case 6:   // tira
        for (uint32_t i = 0; i + 2 < count; i++)
            if (i & 1) raster_tri(run_vs(idx(i + 1)), run_vs(idx(i)), run_vs(idx(i + 2)));
            else raster_tri(run_vs(idx(i)), run_vs(idx(i + 1)), run_vs(idx(i + 2)));
        break;
    case 8:   // lista de retangulos: 3 vertices, o quarto = v0 + v2 - v1
        for (uint32_t i = 0; i + 2 < count; i += 3)
        {
            Vtx v0 = run_vs(idx(i)), v1 = run_vs(idx(i + 1)), v2 = run_vs(idx(i + 2)), v3;
            v3.x = v0.x + v2.x - v1.x; v3.y = v0.y + v2.y - v1.y; v3.z = v0.z;
            for (int k = 0; k < 16; k++) for (int j = 0; j < 4; j++) v3.o[k].v[j] = v0.o[k].v[j] + v2.o[k].v[j] - v1.o[k].v[j];
            raster_tri(v0, v1, v2);
            raster_tri(v0, v2, v3);
        }
        break;
    case 13:   // lista de quadrados
        for (uint32_t i = 0; i + 3 < count; i += 4)
        {
            Vtx v0 = run_vs(idx(i)), v1 = run_vs(idx(i + 1)), v2 = run_vs(idx(i + 2)), v3 = run_vs(idx(i + 3));
            raster_tri(v0, v1, v2); raster_tri(v0, v2, v3);
        }
        break;
    default: break;   // pontos e linhas: ignorados por enquanto
    }
}

// ---------------- PNG (sem zlib: blocos "stored") ----------------
static uint32_t crc_table[256]; static bool crc_init = false;
static uint32_t crc32_(const uint8_t* p, size_t n, uint32_t c = 0xFFFFFFFF)
{
    if (!crc_init) { for (uint32_t i = 0; i < 256; i++) { uint32_t x = i; for (int k = 0; k < 8; k++) x = (x & 1) ? 0xEDB88320u ^ (x >> 1) : x >> 1; crc_table[i] = x; } crc_init = true; }
    for (size_t i = 0; i < n; i++) c = crc_table[(c ^ p[i]) & 0xFF] ^ (c >> 8);
    return c;
}
static void be32w(std::vector<uint8_t>& v, uint32_t x) { v.push_back(x >> 24); v.push_back(x >> 16); v.push_back(x >> 8); v.push_back(x); }
static void chunk(std::vector<uint8_t>& out, const char* type, const std::vector<uint8_t>& data)
{
    be32w(out, (uint32_t)data.size());
    std::vector<uint8_t> td(type, type + 4); td.insert(td.end(), data.begin(), data.end());
    out.insert(out.end(), td.begin(), td.end());
    be32w(out, crc32_(td.data(), td.size()) ^ 0xFFFFFFFF);
}
bool soft_write_png(const char* path, const uint8_t* rgba, int w, int h)
{
    std::vector<uint8_t> raw;
    for (int y = 0; y < h; y++) { raw.push_back(0); raw.insert(raw.end(), rgba + (size_t)y * w * 4, rgba + (size_t)(y + 1) * w * 4); }
    std::vector<uint8_t> z = { 0x78, 0x01 };
    size_t pos = 0;
    while (pos < raw.size())
    {
        size_t n = std::min<size_t>(65535, raw.size() - pos);
        z.push_back(pos + n >= raw.size() ? 1 : 0);
        z.push_back(n & 0xFF); z.push_back(n >> 8); z.push_back(~n & 0xFF); z.push_back((~n >> 8) & 0xFF);
        z.insert(z.end(), raw.begin() + pos, raw.begin() + pos + n);
        pos += n;
    }
    uint32_t a = 1, b = 0;
    for (uint8_t c : raw) { a = (a + c) % 65521; b = (b + a) % 65521; }
    be32w(z, (b << 16) | a);
    std::vector<uint8_t> out = { 0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A };
    std::vector<uint8_t> ihdr; be32w(ihdr, w); be32w(ihdr, h); ihdr.push_back(8); ihdr.push_back(6); ihdr.push_back(0); ihdr.push_back(0); ihdr.push_back(0);
    chunk(out, "IHDR", ihdr); chunk(out, "IDAT", z); chunk(out, "IEND", {});
    FILE* f = fopen(path, "wb");
    if (!f) return false;
    fwrite(out.data(), 1, out.size(), f);
    fclose(f);
    return true;
}