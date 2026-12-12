#pragma once

#include <array>
#include <cstdint>

#include "WPMdlParser.hpp"

namespace wallpaper::mdl_layout
{
// The 26 vertex bits of a mesh flag word in Wallpaper Engine's record order: mask table
// xmmword_140484A20 / size table xmmword_1404849B0, summed by sub_1400EA5B0 for the stride and
// by sub_140266FA0 for an attribute's offset; semantics from the input layout sub_1400D7B60
// (B-D7). A bit outside the table adds nothing to the record, as in WE.
inline constexpr std::array<WPMdlVertexBit, 26> kVertexBits { {
    { 0x00000001u, 12, "a_Position" },
    { 0x00010000u, 16, "a_PositionVec4" },
    { 0x02000000u, 12, "a_PositionC1" },
    { 0x00000002u, 12, "a_Normal" },
    { 0x00000004u, 16, "a_Tangent4" },
    { 0x00800000u, 16, "a_BlendIndices" },
    { 0x01000000u, 16, "a_BlendWeights" },
    { 0x00000008u, 8, "a_TexCoord" },
    { 0x00000010u, 12, "a_TexCoordVec3" },
    { 0x00000020u, 16, "a_TexCoordVec4" },
    { 0x00000040u, 8, "a_TexCoordC1" },
    { 0x00000080u, 12, "a_TexCoordVec3C1" },
    { 0x00000100u, 16, "a_TexCoordVec4C1" },
    { 0x00000200u, 8, "a_TexCoordC2" },
    { 0x00000400u, 12, "a_TexCoordVec3C2" },
    { 0x00000800u, 16, "a_TexCoordVec4C2" },
    { 0x00001000u, 8, "a_TexCoordC3" },
    { 0x00002000u, 12, "a_TexCoordVec3C3" },
    { 0x00004000u, 16, "a_TexCoordVec4C3" },
    { 0x00020000u, 8, "a_TexCoordC4" },
    { 0x00040000u, 12, "a_TexCoordVec3C4" },
    { 0x00080000u, 16, "a_TexCoordVec4C4" },
    { 0x00100000u, 8, "a_TexCoordC5" },
    { 0x00200000u, 12, "a_TexCoordVec3C5" },
    { 0x00400000u, 16, "a_TexCoordVec4C5" },
    { 0x00008000u, 16, "a_Color" },
} };

constexpr uint32_t kBitPosition     = 0x00000001u;
constexpr uint32_t kBitPositionVec4 = 0x00010000u;
constexpr uint32_t kBitNormal       = 0x00000002u;
constexpr uint32_t kBitTangent      = 0x00000004u;
constexpr uint32_t kBitBones        = 0x00800000u;
constexpr uint32_t kBitWeights      = 0x01000000u;

inline uint64_t StrideOf(uint32_t flag) {
    uint64_t stride = 0;
    for (const auto& bit : kVertexBits)
        if ((flag & bit.mask) != 0) stride += bit.bytes;
    return stride;
}

struct MeshTableHeader {
    uint32_t version;
    uint32_t flag;
    uint32_t skin_count;
    uint32_t mesh_count;

    uint64_t min_mesh_bytes() const {
        uint64_t bytes = uint64_t(skin_count) + 4 + 4 + 4; // material terminators, variant, vertex size, index size
        if (version >= 17) bytes += 24;
        if (version >= 15) bytes += 4;
        if (version >= 21) bytes += 2;
        if (version >= 22) bytes += 4;
        return bytes;
    }

    bool fits(uint64_t available) const {
        constexpr uint32_t kMaxMeshes = 4096;
        constexpr uint32_t kMaxSkins  = 4096;
        if (mesh_count == 0 || mesh_count > kMaxMeshes) return false;
        if (skin_count > kMaxSkins) return false;
        return static_cast<uint64_t>(mesh_count) * min_mesh_bytes() <= available;
    }
};
} // namespace wallpaper::mdl_layout
