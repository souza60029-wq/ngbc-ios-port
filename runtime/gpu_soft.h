// gpu_soft.h - renderizador por software da GPU do Xbox 360 (interpretador de microcodigo + rasterizador)
#pragma once
#include <cstdint>
#include <vector>

struct SoftEnv
{
    const uint32_t* reg;                 // 64K registradores da GPU (indice em dwords)
    uint32_t (*rd32)(uint32_t addr);     // le memoria do convidado (big-endian), endereco virtual
    uint16_t (*rd16)(uint32_t addr);
    uint8_t (*rd8)(uint32_t addr);
};

void soft_init(const SoftEnv& env);
void soft_load_shader(int type, const std::vector<uint32_t>& words);   // type 0 = vertex, 1 = pixel; palavras numericas
void soft_draw(uint32_t prim, uint32_t count, const std::vector<uint32_t>& indices);   // indices vazio = auto-indice
void soft_clear(uint32_t rgba);
const uint8_t* soft_frame(int* w, int* h);                          // RGBA 8 bits
bool soft_write_png(const char* path, const uint8_t* rgba, int w, int h);