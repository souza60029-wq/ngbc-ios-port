// input.cpp - controle do Xbox 360 (XInput) alimentado pelos botoes de tela do app.
#include "ngbc.h"

#include <atomic>

static std::atomic<uint32_t> g_buttons{0}, g_packet{1};
static std::atomic<uint32_t> g_trig{0};              // lt | rt << 8
static std::atomic<uint32_t> g_lstick{0}, g_rstick{0};   // x | y << 16 (int16)

#define KTRACE(n) trace_import(#n, ctx)

// chamado pelo app (thread da interface)
void ngbc_set_pad(uint32_t buttons, uint8_t lt, uint8_t rt, int16_t lx, int16_t ly, int16_t rx, int16_t ry)
{
    uint32_t t = lt | (uint32_t)rt << 8;
    uint32_t l = (uint16_t)lx | (uint32_t)(uint16_t)ly << 16, r = (uint16_t)rx | (uint32_t)(uint16_t)ry << 16;
    bool changed = g_buttons.exchange(buttons) != buttons;
    changed |= g_trig.exchange(t) != t;
    changed |= g_lstick.exchange(l) != l;
    changed |= g_rstick.exchange(r) != r;
    if (changed) g_packet++;
}

// XINPUT_STATE: pacote (4) + botoes (2) + gatilhos (1+1) + 4 analogicos (2 cada)
PPC_FUNC(__imp__XamInputGetState)
{
    uint32_t user = ctx.r3.u32, p = ctx.r5.u32;
    if (user != 0 || !p) { ctx.r3.u64 = 0x48F; return; }   // ERROR_DEVICE_NOT_CONNECTED
    uint32_t t = g_trig.load(), l = g_lstick.load(), r = g_rstick.load();
    wr32(p, g_packet.load());
    wr16(p + 4, (uint16_t)g_buttons.load());
    wr8(p + 6, t & 0xFF); wr8(p + 7, (t >> 8) & 0xFF);
    wr16(p + 8, (uint16_t)l); wr16(p + 10, (uint16_t)(l >> 16));
    wr16(p + 12, (uint16_t)r); wr16(p + 14, (uint16_t)(r >> 16));
    ctx.r3.u64 = 0;
}

// XINPUT_CAPABILITIES: tipo/subtipo "controle", flags, gamepad (mascaras) e vibracao
PPC_FUNC(__imp__XamInputGetCapabilities)
{
    KTRACE(XamInputGetCapabilities);
    uint32_t user = ctx.r3.u32, p = ctx.r5.u32;
    if (user != 0 || !p) { ctx.r3.u64 = 0x48F; return; }
    for (uint32_t i = 0; i < 20; i++) wr8(p + i, 0);
    wr8(p, 1); wr8(p + 1, 1);                  // XINPUT_DEVTYPE_GAMEPAD, SUBTYPE_GAMEPAD
    wr16(p + 4, 0xF3FF);                       // botoes disponiveis
    wr8(p + 6, 0xFF); wr8(p + 7, 0xFF);        // gatilhos
    wr16(p + 8, 0xFFFF); wr16(p + 10, 0xFFFF); wr16(p + 12, 0xFFFF); wr16(p + 14, 0xFFFF);
    ctx.r3.u64 = 0;
}

PPC_FUNC(__imp__XamInputSetState) { KTRACE(XamInputSetState); ctx.r3.u64 = 0; }   // vibracao ignorada