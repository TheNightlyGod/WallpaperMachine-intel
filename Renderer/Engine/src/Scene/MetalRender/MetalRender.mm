#include "MetalRender/MetalRender.hpp"

#include "Runtime/RuntimeImageSource.hpp"
#include "Runtime/SceneRuntimeContext.hpp"

#import <CoreGraphics/CoreGraphics.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>

#include "MetalBackdrop.hpp"
#include "MetalDisplayOutput.hpp"
#include "MetalImageLevels.hpp"
#include "MetalPosterCapture.hpp"
#include "MetalSharedImages.hpp"
#include "MetalUpscaler.hpp"
#include "MetalVideoTextures.hpp"

#include "MetalRender/MetalBlend.hpp"
#include "MetalRender/MetalCapability.hpp"
#include "MetalRender/MetalDisplayFraming.hpp"
#include "MetalRender/MetalUpscaling.hpp"
#include "MetalRender/MetalVideoSupport.hpp"
#include "MetalRender/MetalProjection.hpp"
#include "MetalRender/MetalShaderReflection.hpp"
#include "MetalRender/SceneMetalProgram.hpp"
#include "Shader/FallbackProgram.hpp"
#include "Shader/RustShaderIdentity.hpp"
#include "MetalRender/ScenePassDescription.hpp"

#include "RenderGraph/RenderGraph.hpp"
#include "RenderCommon/CopyElision.hpp"
#include "RenderCommon/CustomShaderSlots.hpp"
#include "RenderCommon/SceneRaster.hpp"
#include "RenderCommon/ScenePass.hpp"
#include "RenderCommon/SceneToRenderGraph.hpp"
#include "RenderCommon/StaticSubgraphCache.hpp"
#include "RenderCommon/UnchangedPresent.hpp"

#include "Core/PresentFeedback.hpp"
#include "Image.hpp"
#include "Interface/IImageParser.h"
#include "Interface/IShaderValueUpdater.h"
#include "Scene/Scene.h"
#include "SpecTexs.hpp"
#include "Runtime/SceneRuntimeContext.hpp"
#include "Utils/AutoDeletor.hpp"
#include "Utils/Logging.h"

#include "Utils/Linalg.hpp"

#include <algorithm>
#include <atomic>
#include <bit>
#include <limits>
#include <charconv>
#include <chrono>
#include <deque>
#include <thread>
#include <unordered_set>
#include <cmath>
#include <cstring>
#include <functional>
#include <map>
#include <tuple>
#include <optional>
#include <span>
#include <string_view>
#include <unordered_map>
#include <unordered_set>
#include <utility>
#include <vector>

// The mirrored enumerators the rest of this library is written against have to
// be the framework's own values, or every pipeline is built with plausible
// nonsense. Checked here, where both definitions are visible.
static_assert((uint32_t)wallpaper::metal::MetalBlendFactor::Zero == MTLBlendFactorZero, "");
static_assert((uint32_t)wallpaper::metal::MetalBlendFactor::One == MTLBlendFactorOne, "");
static_assert((uint32_t)wallpaper::metal::MetalBlendFactor::SourceColor == MTLBlendFactorSourceColor,
              "");
static_assert((uint32_t)wallpaper::metal::MetalBlendFactor::OneMinusSourceColor ==
                  MTLBlendFactorOneMinusSourceColor,
              "");
static_assert((uint32_t)wallpaper::metal::MetalBlendFactor::SourceAlpha == MTLBlendFactorSourceAlpha,
              "");
static_assert((uint32_t)wallpaper::metal::MetalBlendFactor::OneMinusSourceAlpha ==
                  MTLBlendFactorOneMinusSourceAlpha,
              "");
static_assert((uint32_t)wallpaper::metal::MetalBlendFactor::DestinationColor ==
                  MTLBlendFactorDestinationColor,
              "");
static_assert((uint32_t)wallpaper::metal::MetalBlendFactor::OneMinusDestinationColor ==
                  MTLBlendFactorOneMinusDestinationColor,
              "");
static_assert((uint32_t)wallpaper::metal::MetalBlendFactor::DestinationAlpha ==
                  MTLBlendFactorDestinationAlpha,
              "");
static_assert((uint32_t)wallpaper::metal::MetalBlendFactor::OneMinusDestinationAlpha ==
                  MTLBlendFactorOneMinusDestinationAlpha,
              "");
static_assert((uint32_t)wallpaper::metal::MetalBlendOperation::Add == MTLBlendOperationAdd, "");
static_assert((uint32_t)wallpaper::metal::MetalCullMode::None == MTLCullModeNone, "");
static_assert((uint32_t)wallpaper::metal::MetalCullMode::Front == MTLCullModeFront, "");
static_assert((uint32_t)wallpaper::metal::MetalCullMode::Back == MTLCullModeBack, "");
static_assert((uint32_t)wallpaper::metal::MetalLoadAction::DontCare == MTLLoadActionDontCare, "");
static_assert((uint32_t)wallpaper::metal::MetalLoadAction::Load == MTLLoadActionLoad, "");
static_assert((uint32_t)wallpaper::metal::MetalLoadAction::Clear == MTLLoadActionClear, "");
static_assert((uint32_t)wallpaper::metal::MetalPixelFormat::RGBA8Unorm == MTLPixelFormatRGBA8Unorm,
              "");
static_assert((uint32_t)wallpaper::metal::MetalPixelFormat::RGBA8Unorm_sRGB ==
                  MTLPixelFormatRGBA8Unorm_sRGB,
              "");
static_assert((uint32_t)wallpaper::metal::MetalPixelFormat::RGBA16Float ==
                  MTLPixelFormatRGBA16Float, "");
static_assert((uint32_t)wallpaper::metal::MetalPixelFormat::BGRA8Unorm == MTLPixelFormatBGRA8Unorm,
              "");
static_assert((uint32_t)wallpaper::metal::MetalPixelFormat::BGRA8Unorm_sRGB ==
                  MTLPixelFormatBGRA8Unorm_sRGB,
              "");
static_assert((uint32_t)wallpaper::metal::MetalPixelFormat::Depth32Float ==
                  MTLPixelFormatDepth32Float,
              "");
static_assert((uint32_t)wallpaper::metal::MetalDepthCompare::Never == MTLCompareFunctionNever, "");
static_assert((uint32_t)wallpaper::metal::MetalDepthCompare::LessEqual ==
                  MTLCompareFunctionLessEqual,
              "");
static_assert((uint32_t)wallpaper::metal::MetalDepthCompare::GreaterEqual ==
                  MTLCompareFunctionGreaterEqual,
              "");
static_assert((uint32_t)wallpaper::metal::MetalDepthCompare::Greater == MTLCompareFunctionGreater, "");

namespace wallpaper::metal
{
namespace
{

/// Frames the CPU may run ahead of the GPU. Two is enough to keep the queue
/// fed without letting the wallpaper build a backlog of work nobody will see.
constexpr NSUInteger kFramesInFlight = 2;

/// Vertex buffers are bound from the top of Metal's buffer argument table
/// downwards, because the translated shader's own resources are placed at the
/// binding indices their GLSL declarations carry, which start at zero. A collision is detected at
/// prepare time rather than assumed away.
constexpr NSUInteger kVertexBufferTopIndex = 30;

/// Render targets are read by later passes and by the presentation blit, so
/// their contents must outlive the pass that wrote them. Nothing here is ever
/// `memoryless`: a memoryless attachment's contents end with its render pass,
/// which is exactly the lifetime these do not have.
constexpr MTLTextureUsage kRenderTargetUsage =
    MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;

MTLPixelFormat SceneTargetFormat(TextureFormat format)
{
    switch (format) {
    case TextureFormat::RGBA8: return MTLPixelFormatRGBA8Unorm;
    case TextureFormat::RGBA16F: return MTLPixelFormatRGBA16Float;
    case TextureFormat::Depth32F: return MTLPixelFormatDepth32Float;
    // The render-target formats of an effect buffer's `format` (WE format table, D item 13).
    case TextureFormat::R8: return MTLPixelFormatR8Unorm;
    case TextureFormat::RG8: return MTLPixelFormatRG8Unorm;
    case TextureFormat::R16F: return MTLPixelFormatR16Float;
    case TextureFormat::RG16F: return MTLPixelFormatRG16Float;
    case TextureFormat::RGB10A2: return MTLPixelFormatRGB10A2Unorm;
    case TextureFormat::RGBA16: return MTLPixelFormatRGBA16Unorm;
    case TextureFormat::RGBA16S: return MTLPixelFormatRGBA16Snorm;
    default: return MTLPixelFormatInvalid;
    }
}

/// Clears a colour target to its authored value, or a shadow atlas to depth 0
/// (the far plane of the reversed depth it is drawn with).
void AttachForClear(MTLRenderPassDescriptor* descriptor, id<MTLTexture> texture, MTLClearColor color)
{
    if (texture.pixelFormat == MTLPixelFormatDepth32Float) {
        descriptor.depthAttachment.texture     = texture;
        descriptor.depthAttachment.loadAction  = MTLLoadActionClear;
        descriptor.depthAttachment.storeAction = MTLStoreActionStore;
        descriptor.depthAttachment.clearDepth  = color.red;
        return;
    }
    descriptor.colorAttachments[0].texture     = texture;
    descriptor.colorAttachments[0].loadAction  = MTLLoadActionClear;
    descriptor.colorAttachments[0].storeAction = MTLStoreActionStore;
    descriptor.colorAttachments[0].clearColor  = color;
}

/// Bytes one texel of a render target holds.
uint64_t SceneTargetBytesPerPixel(TextureFormat format)
{
    switch (format) {
    case TextureFormat::R8: return 1;
    case TextureFormat::RG8:
    case TextureFormat::R16F: return 2;
    case TextureFormat::RGBA16F:
    case TextureFormat::RGBA16:
    case TextureFormat::RGBA16S: return 8;
    default: return 4;
    }
}

MTLClearColor SceneTargetInitialClear(const Scene& scene, const std::string& key)
{
    const auto* target = scene.FindRenderTarget(key);
    if (target == nullptr) return MTLClearColorMake(0.0, 0.0, 0.0, 0.0);
    const auto& c = target->initial_clear;
    return MTLClearColorMake(c[0], c[1], c[2], c[3]);
}

/// Ceiling on the pixels this backend keeps alive only so they can be reused.
/// One budget and one `pinned_bytes` total for the whole scene.
constexpr uint64_t kStaticCacheBudgetBytes = 192ULL * 1024ULL * 1024ULL;

enum class PresentTransfer : uint32_t { Identity, EncodeSRGB, DecodeSRGB };

PresentTransfer TransferFor(MTLPixelFormat format, bool source_linear) {
    const bool destination_linear = format == MTLPixelFormatRGBA16Float ||
        format == MTLPixelFormatBGRA8Unorm_sRGB || format == MTLPixelFormatRGBA8Unorm_sRGB;
    return source_linear == destination_linear ? PresentTransfer::Identity
        : source_linear ? PresentTransfer::EncodeSRGB : PresentTransfer::DecodeSRGB;
}
uint32_t PresentKey(MTLPixelFormat format, PresentTransfer transfer) {
    return static_cast<uint32_t>(format) | (static_cast<uint32_t>(transfer) << 16);
}

constexpr std::string_view kPresentShaderSource = R"(
#include <metal_stdlib>
using namespace metal;

struct OweVertex {
    float2 position;
    float2 texcoord;
};

struct OweVarying {
    float4 position [[position]];
    float2 texcoord;
};

vertex OweVarying owe_present_vertex(uint vertex_id [[vertex_id]],
                                     const device OweVertex* vertices [[buffer(0)]]) {
    OweVarying out;
    out.position = float4(vertices[vertex_id].position, 0.0, 1.0);
    out.texcoord = vertices[vertex_id].texcoord;
    return out;
}

fragment float4 owe_present_fragment(OweVarying in [[stage_in]],
                                     texture2d<float> source [[texture(0)]],
                                     sampler source_sampler [[sampler(0)]]) {
    return source.sample(source_sampler, in.texcoord);
}

float3 encode_srgb(float3 c) {
    c = saturate(c);
    return select(c * 12.92, 1.055 * pow(c, float3(1.0 / 2.4)) - 0.055,
                  c > float3(0.0031308));
}
float3 decode_srgb(float3 c) {
    c = max(c, float3(0.0));
    return select(c / 12.92, pow((c + 0.055) / 1.055, float3(2.4)), c > float3(0.04045));
}
fragment float4 owe_present_encode(OweVarying in [[stage_in]],
                                  texture2d<float> source [[texture(0)]],
                                  sampler source_sampler [[sampler(0)]]) {
    float4 c = source.sample(source_sampler, in.texcoord);
    return float4(encode_srgb(c.rgb), c.a);
}
fragment float4 owe_present_decode(OweVarying in [[stage_in]],
                                  texture2d<float> source [[texture(0)]],
                                  sampler source_sampler [[sampler(0)]]) {
    float4 c = source.sample(source_sampler, in.texcoord);
    return float4(decode_srgb(c.rgb), c.a);
}

// Texel for texel, never filtered: the destination is the source's size and
// format, so each fragment reads exactly the pixel it covers.
fragment float4 owe_copy_fragment(OweVarying in [[stage_in]],
                                  texture2d<float> source [[texture(0)]]) {
    return source.read(uint2(in.position.xy));
}
)";

struct PresentVertex
{
    float position[2];
    float texcoord[2];
};

/// A triangle strip covering the target, with the texture's top row at the top
/// of the image. Metal's normalized device coordinates put -1 at the bottom and
/// its textures put v = 0 at the top, so v = 1 belongs with y = -1. 
constexpr PresentVertex kPresentVertices[4] = {
    { { -1.0f, -1.0f }, { 0.0f, 1.0f } },
    { { -1.0f, 1.0f }, { 0.0f, 0.0f } },
    { { 1.0f, -1.0f }, { 1.0f, 1.0f } },
    { { 1.0f, 1.0f }, { 1.0f, 0.0f } },
};

constexpr PresentVertex kPresentVerticesFlipped[4] = {
    { { -1.0f, -1.0f }, { 1.0f, 1.0f } },
    { { -1.0f, 1.0f }, { 1.0f, 0.0f } },
    { { 1.0f, -1.0f }, { 0.0f, 1.0f } },
    { { 1.0f, 1.0f }, { 0.0f, 0.0f } },
};

double NormalizeScaleFactor(double value)
{
    if (! std::isfinite(value) || value <= 0.0) return 1.0;
    return value;
}

/// The longest side of a 2D texture this device can create, from Apple's
/// published feature-set limits: 16384 from the third GPU family on and on every
/// Mac family, 8192 below that. The Metal API has no query for it, so this is
/// the table the documentation gives.
uint32_t MaxTextureDimension(id<MTLDevice> device)
{
    if (device != nil && ([device supportsFamily:MTLGPUFamilyApple3] ||
                          [device supportsFamily:MTLGPUFamilyMac2])) {
        return 16384;
    }
    return 8192;
}

MTLVertexFormat ToMetalVertexFormat(std::string_view name)
{
    if (name == "r32_sfloat") return MTLVertexFormatFloat;
    if (name == "r32g32_sfloat") return MTLVertexFormatFloat2;
    if (name == "r32g32b32_sfloat") return MTLVertexFormatFloat3;
    if (name == "r32g32b32a32_sfloat") return MTLVertexFormatFloat4;
    if (name == "r32_uint") return MTLVertexFormatUInt;
    if (name == "r32g32_uint") return MTLVertexFormatUInt2;
    if (name == "r32g32b32_uint") return MTLVertexFormatUInt3;
    if (name == "r32g32b32a32_uint") return MTLVertexFormatUInt4;
    if (name == "r32_sint") return MTLVertexFormatInt;
    if (name == "r32g32_sint") return MTLVertexFormatInt2;
    if (name == "r32g32b32_sint") return MTLVertexFormatInt3;
    if (name == "r32g32b32a32_sint") return MTLVertexFormatInt4;
    return MTLVertexFormatInvalid;
}

MTLSamplerAddressMode ToMetalAddressMode(TextureWrap wrap)
{
    switch (wrap) {
    case TextureWrap::CLAMP_TO_EDGE: return MTLSamplerAddressModeClampToEdge;
    case TextureWrap::REPEAT: return MTLSamplerAddressModeRepeat;
    case TextureWrap::CLAMP_TO_BORDER: return MTLSamplerAddressModeClampToBorderColor;
    }
    return MTLSamplerAddressModeClampToEdge;
}

MTLSamplerMinMagFilter ToMetalFilter(TextureFilter filter)
{
    switch (filter) {
    case TextureFilter::LINEAR: return MTLSamplerMinMagFilterLinear;
    case TextureFilter::NEAREST: return MTLSamplerMinMagFilterNearest;
    }
    return MTLSamplerMinMagFilterLinear;
}

/// The Metal format a source image is uploaded in, as stored. A block-compressed (BC) image keeps
/// its blocks in the matching native BC format when the device has them (`block_compression`) and
/// is refused otherwise; it is never decoded here, which would change memory use and filtering.
/// `block_bytes` is non-zero for a block-compressed format, where a row is
/// counted in 4x4 blocks rather than pixels and `bytes_per_pixel` means nothing.
bool ToMetalImageFormat(TextureFormat format, bool block_compression, MTLPixelFormat& out,
                        uint32_t& bytes_per_pixel, uint32_t& block_bytes)
{
    block_bytes = 0;
    switch (format) {
    case TextureFormat::RGBA8:
        out             = MTLPixelFormatRGBA8Unorm;
        bytes_per_pixel = 4;
        return true;
    case TextureFormat::RGBA16F:
        out             = MTLPixelFormatRGBA16Float;
        bytes_per_pixel = 8;
        return true;
    case TextureFormat::RG8:
        out             = MTLPixelFormatRG8Unorm;
        bytes_per_pixel = 2;
        return true;
    case TextureFormat::R8:
        out             = MTLPixelFormatR8Unorm;
        bytes_per_pixel = 1;
        return true;
    // The four block-compressed formats, uploaded as the blocks the file already holds. A device
    // without them refuses the image, and with it the scene, rather than
    // decoding on the CPU into a texture four to eight times the size.
    case TextureFormat::BC1:
        out         = MTLPixelFormatBC1_RGBA;
        block_bytes = 8;
        return block_compression;
    case TextureFormat::BC2:
        out         = MTLPixelFormatBC2_RGBA;
        block_bytes = 16;
        return block_compression;
    case TextureFormat::BC3:
        out         = MTLPixelFormatBC3_RGBA;
        block_bytes = 16;
        return block_compression;
    case TextureFormat::BC7:
        out         = MTLPixelFormatBC7_RGBAUnorm;
        block_bytes = 16;
        return block_compression;
    case TextureFormat::RG16F:
        out             = MTLPixelFormatRG16Float;
        bytes_per_pixel = 4;
        return true;
    case TextureFormat::R16F:
        out             = MTLPixelFormatR16Float;
        bytes_per_pixel = 2;
        return true;
    case TextureFormat::RGB10A2:
        out             = MTLPixelFormatRGB10A2Unorm;
        bytes_per_pixel = 4;
        return true;
    case TextureFormat::RGBA16:
        out             = MTLPixelFormatRGBA16Unorm;
        bytes_per_pixel = 8;
        return true;
    case TextureFormat::RGBA16S:
        out             = MTLPixelFormatRGBA16Snorm;
        bytes_per_pixel = 8;
        return true;
    }
    return false;
}

/// Reads the material texture slot out of a generated chroma-plane resource
/// name. `std::nullopt` for anything else, including the material's own
/// `g_TextureN` names, which have their own reader.
std::optional<std::size_t> VideoChromaSlot(std::string_view name, std::string_view prefix)
{
    if (! name.starts_with(prefix)) return std::nullopt;
    name.remove_prefix(prefix.size());
    if (name.empty()) return std::nullopt;
    if (name.size() > 1 && name.front() == '0') return std::nullopt;
    std::size_t  slot   = 0;
    const auto   result = std::from_chars(name.data(), name.data() + name.size(), slot);
    if (result.ec != std::errc {} || result.ptr != name.data() + name.size()) return std::nullopt;
    return slot;
}

std::optional<std::size_t> VideoChromaTextureSlot(std::string_view name)
{
    return VideoChromaSlot(name, "_we_VideoChroma");
}

std::optional<std::size_t> VideoChromaSamplerSlot(std::string_view name)
{
    return VideoChromaSlot(name, "_we_Sampler__we_VideoChroma");
}

std::string VideoRangeUniformName(std::size_t slot)
{
    return "_we_VideoRange" + std::to_string(slot);
}

std::string VideoMatrixUniformName(std::size_t slot)
{
    return "_we_VideoMatrix" + std::to_string(slot);
}

/// Where one material texture slot's texture and sampler go in Metal's
/// per-stage argument tables. A negative index means that stage does not bind
/// it at all.
struct MetalRenderTextureSlotBinding
{
    int vertex_texture { -1 };
    int fragment_texture { -1 };
    int vertex_sampler { -1 };
    int fragment_sampler { -1 };
    /// What the shader declares the texture to be (reflection's `dimension`). A texture of
    /// another type is not bound in its place: a stand-in of the declared type, reading zero, is,
    /// as a mismatched SRV reads zero in Direct3D.
    MetalDescriptorBinding::Image image { MetalDescriptorBinding::Image::D2 };
    /// The shader samples the slot with a comparison sampler (`sampler2DComparison`).
    bool comparison { false };

    [[nodiscard]] bool bound() const { return vertex_texture >= 0 || fragment_texture >= 0; }
};

/// Whether `texture` can be bound where the shader declares `image`.
bool TextureMatchesDeclaration(id<MTLTexture> texture, MetalDescriptorBinding::Image image)
{
    using Image      = MetalDescriptorBinding::Image;
    const bool depth = texture.pixelFormat == MTLPixelFormatDepth32Float ||
                       texture.pixelFormat == MTLPixelFormatDepth16Unorm ||
                       texture.pixelFormat == MTLPixelFormatDepth32Float_Stencil8;
    switch (image) {
    // A non-comparison 2D SRV can read depth as a scalar channel. Metal
    // permits a depth texture on texture2d<float>; treating it as a shape
    // mismatch silently replaced valid depth reads with the zero stand-in.
    case Image::D2: return texture.textureType == MTLTextureType2D;
    case Image::D3: return texture.textureType == MTLTextureType3D;
    case Image::D2Ms: return texture.textureType == MTLTextureType2DMultisample && ! depth;
    case Image::Depth2D: return texture.textureType == MTLTextureType2D && depth;
    case Image::Other: return true;
    }
    return true;
}

/// One program's resource bindings, matched on the original GLSL names.
struct MetalResourcePlan
{
    int                                                  vertex_uniform_slot { -1 };
    int                                                  fragment_uniform_slot { -1 };
    std::vector<MetalRenderTextureSlotBinding>           texture_slots;
    MetalRenderTextureSlotBinding                        chroma {};
    bool                                                 has_chroma { false };
    /// Material texture slot the chroma plane belongs to.
    std::size_t                                          chroma_slot { 0 };
};

/// Builds the binding plan for one translated program. Returns an empty string
/// on success and the reason otherwise; both the ordinary program and the plane
/// variant go through this, so the two cannot disagree about how a resource
/// name becomes a slot.
std::string BuildMetalResourcePlan(const std::vector<SceneMetalStage>& stages,
                                   const MetalUniformBlock*            uniform_block,
                                   std::size_t                         texture_count,
                                   const std::vector<uint32_t>&        active_texture_slots,
                                   MetalResourcePlan&                  out)
{
    out.texture_slots.assign(texture_count, MetalRenderTextureSlotBinding {});
    // A slot the shader declares but never samples needs no texture behind it:
    // the GLSL preprocessor already dropped it and Metal leaves an
    // unused argument unbound. Naga's
    // MSL writer may still name that argument. One the shader does sample, with
    // nothing in the material to bind, is a genuine failure and stays one.
    const auto sampled = [&active_texture_slots](std::size_t slot) {
        return std::find(active_texture_slots.begin(), active_texture_slots.end(),
                         static_cast<uint32_t>(slot)) != active_texture_slots.end();
    };
    for (const auto& stage : stages) {
        const bool vertex_stage = stage.kind == SceneMetalStageKind::Vertex;
        for (const auto& binding : stage.bindings) {
            if (binding.set != 0) {
                return "a shader binds a resource outside descriptor set 0";
            }
            // Analysis drops an unused uniform block; Naga's MSL writer may still
            // name `GlobalUniforms` as a buffer argument. There is nothing to
            // bind then: bind the block when reflection kept it,
            // otherwise leave the argument unbound.
            if (binding.name == "GlobalUniforms" ||
                (uniform_block != nullptr && binding.name == uniform_block->name)) {
                if (binding.slot_kind != SceneMetalSlotKind::Buffer) {
                    return "a shader binds its uniform block as something other than a buffer";
                }
                if (uniform_block != nullptr) {
                    (vertex_stage ? out.vertex_uniform_slot : out.fragment_uniform_slot) =
                        static_cast<int>(binding.slot);
                }
                continue;
            }
            if (const auto chroma = VideoChromaTextureSlot(binding.name); chroma.has_value()) {
                if (binding.slot_kind != SceneMetalSlotKind::Texture) {
                    return "a shader binds a video plane as something other than a texture";
                }
                if (out.has_chroma && out.chroma_slot != *chroma) {
                    return "a shader binds more than one video plane";
                }
                out.has_chroma  = true;
                out.chroma_slot = *chroma;
                (vertex_stage ? out.chroma.vertex_texture : out.chroma.fragment_texture) =
                    static_cast<int>(binding.slot);
                continue;
            }
            if (const auto chroma = VideoChromaSamplerSlot(binding.name); chroma.has_value()) {
                if (binding.slot_kind != SceneMetalSlotKind::Sampler) {
                    return "a shader binds a video plane sampler as something else";
                }
                if (out.has_chroma && out.chroma_slot != *chroma) {
                    return "a shader binds more than one video plane";
                }
                out.has_chroma  = true;
                out.chroma_slot = *chroma;
                (vertex_stage ? out.chroma.vertex_sampler : out.chroma.fragment_sampler) =
                    static_cast<int>(binding.slot);
                continue;
            }
            const auto texture_slot = render::CustomShaderTextureSlot(binding.name);
            if (texture_slot.has_value()) {
                if (! sampled(*texture_slot)) continue;
                if (*texture_slot >= out.texture_slots.size()) {
                    return "a shader samples texture slot " + std::to_string(*texture_slot) +
                           ", which the material does not have";
                }
                auto& slot = out.texture_slots[*texture_slot];
                if (binding.slot_kind == SceneMetalSlotKind::Texture) {
                    (vertex_stage ? slot.vertex_texture : slot.fragment_texture) =
                        static_cast<int>(binding.slot);
                } else if (binding.slot_kind == SceneMetalSlotKind::Sampler) {
                    (vertex_stage ? slot.vertex_sampler : slot.fragment_sampler) =
                        static_cast<int>(binding.slot);
                } else {
                    return "a shader binds a texture as a buffer";
                }
                continue;
            }
            const auto sampler_slot = render::CustomShaderSamplerSlot(binding.name);
            if (sampler_slot.has_value()) {
                if (! sampled(*sampler_slot)) continue;
                if (*sampler_slot >= out.texture_slots.size()) {
                    return "a shader samples texture slot " + std::to_string(*sampler_slot) +
                           ", which the material does not have";
                }
                auto& slot = out.texture_slots[*sampler_slot];
                (vertex_stage ? slot.vertex_sampler : slot.fragment_sampler) =
                    static_cast<int>(binding.slot);
                continue;
            }
            return "a shader binds a resource the native renderer does not recognise: " +
                   binding.name;
        }
    }
    return {};
}

/// Matrices the Metal backend has to carry through its clip-space fold.
/// `MetalClipSpaceFold` is the identity on every convention pair this renderer
/// has met, but the fold is applied rather than skipped so that a future change
/// to either convention is honoured instead of silently ignored.
/// Identity of a translated program, from what it actually contains.
///
/// Deliberately not the address of the object holding it. An address is unique
/// only while that object lives: two scenes loaded one after another can put
/// different programs at the same address, and a cache keyed on it would hand
/// the second scene the first one's pipeline. The content is also what makes
/// reuse real -- two surfaces showing the same wallpaper translate to the same
/// Metal source and can share one library and one pipeline.
uint64_t ProgramContentId(const std::vector<SceneMetalStage>& stages)
{
    uint64_t hash = 0xcbf29ce484222325ULL;
    const auto fold = [&hash](const void* data, std::size_t size) {
        const auto* bytes = static_cast<const uint8_t*>(data);
        for (std::size_t i = 0; i < size; ++i) {
            hash ^= bytes[i];
            hash *= 1099511628211ULL;
        }
    };
    for (const auto& stage : stages) {
        const auto kind = static_cast<uint8_t>(stage.kind);
        fold(&kind, sizeof(kind));
        fold(stage.entry_point.data(), stage.entry_point.size());
        fold(stage.language_version.data(), stage.language_version.size());
        fold(stage.source.data(), stage.source.size());
    }
    return hash;
}

/// Compiled Metal libraries and pipeline states, shared for as long as the
/// process runs.
///
/// Scoped by device, because a `MTLLibrary` and a `MTLRenderPipelineState`
/// belong to the device that created them and are not portable to another. Held
/// across scene loads and across surfaces on purpose: the expensive part of
/// preparing a wallpaper is the Metal compiler, and the second surface showing
/// the same wallpaper -- or the same wallpaper loaded again after a display
/// change -- must not pay for it twice.
///
/// Bounded: past the cap nothing new is remembered and the caller still gets a
/// correctly built object, so a long session cannot grow this without limit.
/// Nothing is evicted, because evicting one entry of a scene that is still
/// drawing would simply make it compile again on the next graph build.
class MetalProgramCache
{
public:
    static constexpr std::size_t kMaxLibraries = 256;
    static constexpr std::size_t kMaxPipelines = 512;

    static MetalProgramCache& shared()
    {
        static MetalProgramCache cache;
        return cache;
    }

#ifdef WESCENE_BUILD_TESTS
    /// Drops the open archives without changing where they live, so the next
    /// pipeline reads the published file exactly as a new launch would.
    void reopenArchives()
    {
        waitForArchiveWrites();
        const std::lock_guard lock { m_mutex };
        forgetArchivesLocked();
    }

    /// Lets every write already scheduled run, keeping the open archives.
    void finishArchiveWrites() { waitForArchiveWrites(); }

    [[nodiscard]] MetalRender::ArchiveResidency archiveResidency() const
    {
        const std::lock_guard lock { m_mutex };
        MetalRender::ArchiveResidency residency;
        residency.stores              = m_archives.size();
        residency.generation_records  = m_archive_write_generations.size();
        return residency;
    }

    [[nodiscard]] MetalRender::ArchiveStoreState archiveStore(std::string_view root) const
    {
        MetalRender::ArchiveStoreState state;
        const std::lock_guard lock { m_mutex };
        for (const auto& [archive_id, entry] : m_archives) {
            if (archive_id.second != root || ! entry.attempted) continue;
            state.open        = true;
            state.descriptors = entry.descriptors.size();
            state.identity    = entry.identity;
            state.writes      = entry.writes;
            state.collector   = (__bridge const void*)entry.collector;
        }
        return state;
    }

    /// While suspended nothing queued on the archive queue runs.
    void suspendArchiveQueue(bool suspended)
    {
        if (suspended == m_archive_queue_suspended) return;
        m_archive_queue_suspended = suspended;
        if (suspended) {
            dispatch_suspend(m_archive_queue);
        } else {
            dispatch_resume(m_archive_queue);
        }
    }

    bool buildArchivedPipeline(std::string_view archive_root, uint32_t variant)
    {
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        if (device == nil) return false;
        static const char kSource[] =
            "#include <metal_stdlib>\nusing namespace metal;\n"
            "vertex float4 archive_vertex(uint i [[vertex_id]]) {\n"
            "  float2 p[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };\n"
            "  return float4(p[i], 0.0, 1.0);\n}\n"
            "fragment half4 archive_fragment() { return half4(1.0h); }\n";
        std::vector<SceneMetalStage> stages(2);
        stages[0].kind        = SceneMetalStageKind::Vertex;
        stages[0].source      = kSource;
        stages[0].entry_point = "archive_vertex";
        stages[1].kind        = SceneMetalStageKind::Fragment;
        stages[1].source      = kSource;
        stages[1].entry_point = "archive_fragment";
        MetalPipelineKey key;
        key.program_id   = 0xA4C41FEull + variant;
        key.color_format = MetalPixelFormat::BGRA8Unorm;
        std::string error;
        return pipelineFor(device, key, stages, nil, archive_root, &error) != nil;
    }
#endif

    [[nodiscard]] MetalPipelineArchiveStatus archiveStatus() const
    {
        const std::lock_guard lock { m_mutex };
        MetalPipelineArchiveStatus status;
        for (const auto& [archive_id, entry] : m_archives) {
            (void)archive_id;
            if (entry.loaded != nil) status.available = true;
        }
        status.collected = m_archive_collected.load(std::memory_order_relaxed);
        status.published = m_archive_published.load(std::memory_order_relaxed);
        return status;
    }

    /// How many times a Metal shader source has actually been handed to the
    /// compiler. Diagnostic: nothing schedules on it, and it is the only way a
    /// test can tell a cache hit from a second compile that produced an
    /// identical result.
    [[nodiscard]] uint64_t compileCount() const
    {
        return m_compiles.load(std::memory_order_relaxed);
    }

    id<MTLLibrary> libraryFor(id<MTLDevice> device, const SceneMetalStage& stage,
                              std::string* error)
    {
        if (device == nil) return nil;
        const uint64_t registry = device.registryID;
        {
            const std::lock_guard lock { m_mutex };
            auto& entry = m_devices[registry];
            if (auto found = entry.libraries.find(stage.source); found != entry.libraries.end()) {
                return found->second;
            }
        }

        // Outside the lock: this is the Metal shader compiler, and holding a
        // process-wide lock across it would make one surface's compile block
        // every other surface's.
        NSError*  compile_error = nil;
        NSString* source        = [[NSString alloc] initWithBytes:stage.source.data()
                                                    length:stage.source.size()
                                                  encoding:NSUTF8StringEncoding];
        MTLCompileOptions* options = [MTLCompileOptions new];
        m_compiles.fetch_add(1, std::memory_order_relaxed);
        id<MTLLibrary>     library = [device newLibraryWithSource:source
                                                     options:options
                                                       error:&compile_error];
        if (library == nil) {
            if (error != nullptr) {
                *error = std::string("a shader could not be compiled by Metal: ") +
                         (compile_error != nil ? compile_error.localizedDescription.UTF8String
                                               : "unknown error");
            }
            return nil;
        }

        const std::lock_guard lock { m_mutex };
        auto& entry = m_devices[registry];
        // Another thread may have compiled the same source meanwhile. Keeping
        // the one already published keeps the mapping single-valued.
        if (auto found = entry.libraries.find(stage.source); found != entry.libraries.end()) {
            return found->second;
        }
        if (entry.libraries.size() < kMaxLibraries) entry.libraries.emplace(stage.source, library);
        return library;
    }

    /// `archive_root` is the asking renderer's own regenerable cache directory,
    /// not a process-wide setting. Two displays showing different wallpapers
    /// have different ones, and each files its pipelines under its own scene;
    /// the library and pipeline caches above stay shared by device, because a
    /// compiled program is the same program whichever wallpaper wanted it.
    id<MTLRenderPipelineState> pipelineFor(id<MTLDevice> device, const MetalPipelineKey& key,
                                           const std::vector<SceneMetalStage>& stages,
                                           MTLVertexDescriptor* vertex_descriptor,
                                           std::string_view     archive_root,
                                           std::string* error)
    {
        if (device == nil) return nil;
        const uint64_t registry = device.registryID;
        {
            const std::lock_guard lock { m_mutex };
            auto& entry = m_devices[registry];
            if (auto found = entry.pipelines.find(key); found != entry.pipelines.end()) {
                return found->second;
            }
        }

        id<MTLFunction> vertex_function   = nil;
        id<MTLFunction> fragment_function = nil;
        for (const auto& stage : stages) {
            id<MTLLibrary> library = libraryFor(device, stage, error);
            if (library == nil) return nil;
            NSString*       name     = [NSString stringWithUTF8String:stage.entry_point.c_str()];
            id<MTLFunction> function = [library newFunctionWithName:name];
            if (function == nil) {
                if (error != nullptr) {
                    *error = "a translated shader has no entry point named " + stage.entry_point;
                }
                return nil;
            }
            if (stage.kind == SceneMetalStageKind::Vertex) {
                vertex_function = function;
            } else {
                fragment_function = function;
            }
        }
        if (vertex_function == nil || fragment_function == nil) {
            if (error != nullptr) *error = "a translated shader is missing a stage";
            return nil;
        }

        MTLRenderPipelineDescriptor* descriptor = [MTLRenderPipelineDescriptor new];
        descriptor.vertexFunction               = vertex_function;
        descriptor.fragmentFunction             = fragment_function;
        descriptor.vertexDescriptor             = vertex_descriptor;
        descriptor.rasterSampleCount            = key.sample_count;
        descriptor.alphaToCoverageEnabled       = key.blend.alpha_to_coverage;
        if (key.depth_format != MetalPixelFormat::Invalid) {
            descriptor.depthAttachmentPixelFormat =
                static_cast<MTLPixelFormat>(key.depth_format);
        }

        MTLRenderPipelineColorAttachmentDescriptor* attachment = descriptor.colorAttachments[0];
        attachment.pixelFormat = static_cast<MTLPixelFormat>(key.color_format);
        attachment.writeMask   = key.write_alpha ? MTLColorWriteMaskAll
                                                 : (MTLColorWriteMaskRed | MTLColorWriteMaskGreen |
                                                  MTLColorWriteMaskBlue);
        attachment.blendingEnabled = key.blend.blending_enabled;
        if (key.blend.blending_enabled) {
            attachment.rgbBlendOperation =
                static_cast<MTLBlendOperation>(key.blend.rgb_operation);
            attachment.alphaBlendOperation =
                static_cast<MTLBlendOperation>(key.blend.alpha_operation);
            attachment.sourceRGBBlendFactor =
                static_cast<MTLBlendFactor>(key.blend.source_rgb);
            attachment.destinationRGBBlendFactor =
                static_cast<MTLBlendFactor>(key.blend.destination_rgb);
            attachment.sourceAlphaBlendFactor =
                static_cast<MTLBlendFactor>(key.blend.source_alpha);
            attachment.destinationAlphaBlendFactor =
                static_cast<MTLBlendFactor>(key.blend.destination_alpha);
        }

        // The archive is offered to Metal, never depended on. Whatever it can
        // supply is reused; anything it cannot is compiled exactly as before,
        // and a wallpaper is never refused a pipeline because a cache missed.
        // That is also why the strict "fail on archive miss" option is not used
        // here: it would turn a cold cache into a wallpaper that does not load.
        if (id<MTLBinaryArchive> archive = loadedArchive(device, archive_root); archive != nil) {
            descriptor.binaryArchives = @[ archive ];
        }

        NSError*                   pipeline_error = nil;
        id<MTLRenderPipelineState> state =
            [device newRenderPipelineStateWithDescriptor:descriptor error:&pipeline_error];
        if (state == nil) {
            if (error != nullptr) {
                *error = std::string("a shader pipeline could not be created: ") +
                         (pipeline_error != nil ? pipeline_error.localizedDescription.UTF8String
                                                : "unknown error");
            }
            return nil;
        }

        collectIntoArchive(device, archive_root, key, descriptor);

        const std::lock_guard lock { m_mutex };
        auto& entry = m_devices[registry];
        if (auto found = entry.pipelines.find(key); found != entry.pipelines.end()) {
            return found->second;
        }
        if (entry.pipelines.size() < kMaxPipelines) entry.pipelines.emplace(key, state);
        return state;
    }

#ifdef WESCENE_BUILD_TESTS
    /// Asks the archive, strictly, for every pipeline this process has built.
    ///
    /// The strict option belongs to a check and not to a wallpaper: it is the
    /// only way to tell "the archive supplied this" from "Metal compiled it
    /// again quickly", and it is exactly the answer a test needs. Returns false
    /// when there is no archive, when nothing has been built, or when any
    /// descriptor is not in the archive.
    bool archiveServesEverySeenPipeline()
    {
        // Let the writes land and forget the open handles, so what answers
        // below is the published file and not this run's in-memory collector.
        reopenArchives();

        struct Seen
        {
            id<MTLDevice>                device;
            std::string                  root;
            MTLRenderPipelineDescriptor* descriptor;
        };
        std::vector<Seen> seen;
        {
            const std::lock_guard lock { m_mutex };
            for (auto& [archive_id, entry] : m_archives) {
                if (entry.device == nil) continue;
                for (const auto& descriptor : entry.descriptors) {
                    seen.push_back(Seen { entry.device, archive_id.second, descriptor });
                }
            }
        }
        if (seen.empty()) return false;

        for (const auto& [device, root, descriptor] : seen) {
            // Opened the way a later launch opens it, from the published file.
            id<MTLBinaryArchive> archive = loadedArchive(device, root);
            if (archive == nil) return false;
            MTLRenderPipelineDescriptor* probe = [descriptor copy];
            probe.binaryArchives               = @[ archive ];
            NSError* miss                      = nil;
            id<MTLRenderPipelineState> state =
                [device newRenderPipelineStateWithDescriptor:probe
                                                     options:MTLPipelineOptionFailOnBinaryArchiveMiss
                                                  reflection:nil
                                                       error:&miss];
            if (state == nil) return false;
        }
        return true;
    }
#endif

private:
    struct DeviceEntry
    {
        std::unordered_map<std::string, id<MTLLibrary>> libraries;
        std::unordered_map<MetalPipelineKey, id<MTLRenderPipelineState>, MetalPipelineKeyHash>
            pipelines;
    };

    /// One store, identified by the device it was built for and the directory
    /// it lives in. Keyed by both because a Mac showing two wallpapers has one
    /// device and two caches, and filing either one's pipelines under the
    /// other's directory would lose them on the next wallpaper change.
    using ArchiveId = std::pair<uint64_t, std::string>;
    struct ArchiveIdHash
    {
        std::size_t operator()(const ArchiveId& key) const
        {
            return std::hash<uint64_t> {}(key.first) ^ (std::hash<std::string> {}(key.second) << 1);
        }
    };
    struct ArchiveEntry
    {
        /// Read-only, handed to descriptors. Never mutated after it is created,
        /// so the render thread can attach it while the collector below is
        /// being written on the archive queue.
        id<MTLBinaryArchive>                   loaded { nil };
        /// The one object `addRenderPipelineFunctions` is called on, touched
        /// only from `m_archive_queue`.
        id<MTLBinaryArchive>                   collector { nil };
        NSURL*                                 url { nil };
        id<MTLDevice>                          device { nil };
        bool                                   attempted { false };
        /// Names this opening of the store. A store that is let go and opened again under
        /// the same path is a different store with a different collector, and work captured
        /// for the first must not reach the second. Zero while the store is not open.
        uint64_t                               identity { 0 };
#ifdef WESCENE_BUILD_TESTS
        /// Writes started for this opening of the store.
        uint64_t                               writes { 0 };
#endif
        std::unordered_set<MetalPipelineKey, MetalPipelineKeyHash> keys;
        std::vector<MTLRenderPipelineDescriptor*>                  descriptors;
    };

    /// Caller holds `m_mutex`. Keeps the number of stores one session holds
    /// open bounded: each carries two archive objects and the descriptors that
    /// went into them, and a user switching wallpapers all afternoon would
    /// otherwise accumulate one per wallpaper.
    ///
    /// The oldest is released, not deleted: its file stays on disk, and the
    /// next pipeline for that wallpaper opens it again. A write still waiting
    /// out its debounce when its store is released is lost, which costs that
    /// wallpaper one recompile on a later launch and nothing else.
    void rememberStoreLocked(const ArchiveId& archive_id)
    {
        // A store opened again after being forgotten is in the order once, at the end.
        std::erase(m_archive_order, archive_id);
        m_archive_order.push_back(archive_id);
        while (m_archive_order.size() > kMaxArchiveStores) {
            const auto oldest = m_archive_order.front();
            m_archive_order.pop_front();
            if (oldest == archive_id) continue;
            m_archives.erase(oldest);
            m_archive_write_generations.erase(oldest);
        }
    }

    /// Caller holds `m_mutex`. The pipelines already built are objects and are
    /// untouched; only the stores they would be filed in are let go.
    void forgetArchivesLocked()
    {
        for (auto& [archive_id, entry] : m_archives) {
            (void)archive_id;
            entry.loaded    = nil;
            entry.collector = nil;
            entry.attempted = false;
            entry.identity  = 0;
            entry.keys.clear();
        }
    }

    MetalProgramCache()
    {
        m_archive_queue = dispatch_queue_create("owe.metal.pipeline-archive",
                                                dispatch_queue_attr_make_with_qos_class(
                                                    DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
    }

    /// One file per device and per compiler identity.
    ///
    /// The device's own registry id is not part of it: that number is assigned
    /// at boot and would give a different file every restart, which is the one
    /// thing a cache that exists to survive restarts must not do. What is in it
    /// is what actually decides whether a stored pipeline is usable -- which
    /// GPU, and which shader toolchain produced the source. Metal rejects a
    /// file it cannot use anyway; this only stops two incompatible stores from
    /// fighting over one name.
    static std::string ArchiveFileName(id<MTLDevice> device)
    {
        std::string name = device.name != nil ? device.name.UTF8String : "device";
        for (auto& character : name) {
            if (! std::isalnum(static_cast<unsigned char>(character))) character = '-';
        }
        const auto identity = shader::RustShaderCacheIdentity();
        uint64_t   digest   = 1469598103934665603ull;
        for (const char character : identity) {
            digest ^= static_cast<unsigned char>(character);
            digest *= 1099511628211ull;
        }
        char suffix[17] {};
        std::snprintf(suffix, sizeof(suffix), "%016llx",
                      static_cast<unsigned long long>(digest));
        return "pipelines-" + name + "-" + suffix + ".metallib-archive";
    }

    /// The archive to attach to descriptors, opening or creating it once.
    id<MTLBinaryArchive> loadedArchive(id<MTLDevice> device, std::string_view archive_root)
    {
        if (device == nil || archive_root.empty()) return nil;
        const ArchiveId archive_id { device.registryID, std::string(archive_root) };
        {
            const std::lock_guard lock { m_mutex };
            auto& entry = m_archives[archive_id];
            if (entry.attempted) return entry.loaded;
        }

        const std::string root { archive_root };
        NSString* directory = [NSString stringWithUTF8String:root.c_str()];
        NSURL*    url       = [[NSURL fileURLWithPath:directory isDirectory:YES]
            URLByAppendingPathComponent:[NSString
                                            stringWithUTF8String:ArchiveFileName(device).c_str()]];
        [[NSFileManager defaultManager] createDirectoryAtURL:[url URLByDeletingLastPathComponent]
                                 withIntermediateDirectories:YES
                                                  attributes:nil
                                                       error:nil];

        // Two objects from the same file on purpose. The one handed to
        // descriptors is never written, so no write can race a pipeline
        // creation; the one written to is loaded from the same file, so
        // serialising it republishes everything previous runs stored instead of
        // replacing the file with only what this run happened to build.
        const auto open = [&url](id<MTLDevice> owner, bool required) -> id<MTLBinaryArchive> {
            MTLBinaryArchiveDescriptor* descriptor = [MTLBinaryArchiveDescriptor new];
            descriptor.url                         = url;
            NSError*             failure           = nil;
            id<MTLBinaryArchive> archive = [owner newBinaryArchiveWithDescriptor:descriptor
                                                                          error:&failure];
            if (archive != nil || ! required) return archive;
            // Missing, from another GPU, or damaged: all the same answer. Start
            // an empty one so this run can still contribute, and let the next
            // launch read what it writes.
            descriptor.url = nil;
            return [owner newBinaryArchiveWithDescriptor:descriptor error:&failure];
        };

        // `loaded` stays nil on a first run: there is no file, so there is
        // nothing to offer a descriptor, and attaching the collector instead
        // would put an object the archive queue mutates in the path of a thread
        // that is drawing.
        id<MTLBinaryArchive> loaded    = open(device, false);
        id<MTLBinaryArchive> collector = open(device, true);

        const std::lock_guard lock { m_mutex };
        auto& entry = m_archives[archive_id];
        // Another thread may have opened the same file meanwhile -- the render
        // thread and the variant queue both create pipelines. Keeping the pair
        // already published keeps one collector authoritative, so an addition
        // dispatched against it is not lost when this one is discarded.
        if (entry.attempted) return entry.loaded;
        entry.attempted = true;
        entry.identity  = ++m_archive_identities;
        rememberStoreLocked(archive_id);
        entry.device    = device;
        entry.url       = url;
        entry.loaded    = loaded;
        entry.collector = collector;
        return entry.loaded;
    }

    /// Remembers a pipeline the archive did not already hold.
    ///
    /// The work happens on a serial queue of its own: adding to an archive
    /// compiles, and writing one touches the disk, neither of which belongs on
    /// a thread that is trying to draw. Each addition schedules one write,
    /// which coalesces with any other pending write -- a wallpaper with twenty
    /// pipelines publishes the file once, not twenty times.
    void collectIntoArchive(id<MTLDevice> device, std::string_view archive_root,
                            const MetalPipelineKey&      key,
                            MTLRenderPipelineDescriptor* descriptor)
    {
        if (device == nil || archive_root.empty()) return;
        const ArchiveId      archive_id { device.registryID, std::string(archive_root) };
        id<MTLBinaryArchive> collector = nil;
        uint64_t             identity  = 0;
        {
            const std::lock_guard lock { m_mutex };
            // Looked up, not made: a store that is not open stays closed.
            const auto found = m_archives.find(archive_id);
            if (found == m_archives.end()) return;
            auto& entry = found->second;
            if (entry.collector == nil) return;
            if (entry.keys.size() >= kMaxArchivedPipelines) return;
            if (! entry.keys.insert(key).second) return;
            collector = entry.collector;
            identity  = entry.identity;
        }

        // Copied, and without the archives it was created against: what is
        // stored is the pipeline, not a reference to the store it came from.
        MTLRenderPipelineDescriptor* stored = [descriptor copy];
        stored.binaryArchives                = nil;
        m_archive_collected.fetch_add(1, std::memory_order_relaxed);
        dispatch_async(m_archive_queue, ^{
            NSError* failure = nil;
            if (! [collector addRenderPipelineFunctionsWithDescriptor:stored error:&failure]) {
                // Remembered by omission: the key stays in `keys`, so this
                // descriptor is not offered again and the same failure is not
                // produced for every frame that rebuilds the graph.
                LOG_INFO("metal pipeline archive did not accept a pipeline: %s",
                         failure != nil ? failure.localizedDescription.UTF8String : "unknown");
                return;
            }
            {
                const std::lock_guard lock { m_mutex };
                // This completion belongs to the store it was captured for. If that
                // store was let go meanwhile (and perhaps opened again under the same
                // path) there is nothing left to tell.
                const auto found = m_archives.find(archive_id);
                if (found == m_archives.end() || found->second.identity != identity) return;
                auto& entry = found->second;
                // Bounded on its own account: `keys` is emptied when the store
                // is reopened, and this must not grow with every reopen.
                if (entry.descriptors.size() < kMaxArchivedPipelines) {
                    entry.descriptors.push_back(stored);
                }
            }
            scheduleArchiveWrite(archive_id, identity);
        });
    }

    /// Publishes one store's collector, on the archive queue, at most once per
    /// burst of additions to that store.
    ///
    /// The generation is per store, not global: a Mac with two GPUs, or two
    /// wallpapers with their own caches, must not have one store's pending
    /// write cancelled by an addition to another.
    ///
    /// `identity` is the opening of the store the addition was made to. A record
    /// is kept, and a write scheduled, only while that same opening is open.
    void scheduleArchiveWrite(const ArchiveId& requested, uint64_t identity)
    {
        // Copied into a local before the block is built. A block that names a
        // reference parameter captures the reference, not the referent, and
        // this one outlives the caller by two seconds.
        const ArchiveId archive_id = requested;
        uint64_t        generation = 0;
        {
            const std::lock_guard lock { m_mutex };
            const auto found = m_archives.find(archive_id);
            if (found == m_archives.end() || found->second.identity != identity) return;
            generation = ++m_archive_write_generations[archive_id];
        }
        m_archive_writes_pending.fetch_add(1, std::memory_order_relaxed);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, static_cast<int64_t>(2 * NSEC_PER_SEC)),
                       m_archive_queue,
                       ^{
                           bool current = false;
                           {
                               const std::lock_guard lock { m_mutex };
                               const auto found      = m_archives.find(archive_id);
                               const auto generation_record = m_archive_write_generations.find(archive_id);
                               current = found != m_archives.end() && found->second.identity == identity &&
                                         generation_record != m_archive_write_generations.end() &&
                                         generation_record->second == generation;
                           }
                           if (current) writeArchive(archive_id, identity);
                           m_archive_writes_pending.fetch_sub(1, std::memory_order_relaxed);
                       });
    }

    /// Runs only on `m_archive_queue`.
    void writeArchive(const ArchiveId& archive_id, uint64_t identity)
    {
        id<MTLBinaryArchive> collector = nil;
        NSURL*               url       = nil;
        {
            const std::lock_guard lock { m_mutex };
            auto found = m_archives.find(archive_id);
            // Only the store this write was scheduled for is published by it.
            if (found == m_archives.end() || found->second.identity != identity) return;
#ifdef WESCENE_BUILD_TESTS
            ++found->second.writes;
#endif
            collector = found->second.collector;
            url       = found->second.url;
        }
        if (collector == nil || url == nil) return;

        // Serialised in this process's own temporary folder, never beside the
        // store. Metal writes a scratch file next to the destination and
        // corrupts the heap when that folder is deleted under it (a double free
        // in its error path), and the store lives in a regenerable cache that
        // clearing the cache or removing a wallpaper deletes whenever it likes.
        // Only plain file operations touch the store's folder, and those fail
        // cleanly when it has gone.
        NSFileManager* files   = [NSFileManager defaultManager];
        NSURL*         scratch = [NSURL
            fileURLWithPath:[NSTemporaryDirectory()
                                stringByAppendingPathComponent:
                                    [NSString stringWithFormat:@"owe-pipelines-%d-%llu.metallib-archive",
                                                               getpid(),
                                                               ++m_archive_scratch_serial]]];
        NSError* failure = nil;
        if (! [collector serializeToURL:scratch error:&failure]) {
            LOG_INFO("metal pipeline archive could not be written: %s",
                     failure != nil ? failure.localizedDescription.UTF8String : "unknown");
            [files removeItemAtURL:scratch error:nil];
            return;
        }

        // Then beside the real file and moved over it. Another process
        // writing the same store at the same moment replaces it whole rather
        // than interleaving with this one, and a reader never opens a file that
        // is half written.
        NSURL* staged = [NSURL
            fileURLWithPath:[[url path] stringByAppendingFormat:@".tmp%d", getpid()]];
        [files removeItemAtURL:staged error:nil];
        NSError* stage_error = nil;
        if (! [files moveItemAtURL:scratch toURL:staged error:&stage_error]) {
            LOG_INFO("metal pipeline archive could not be published: %s",
                     stage_error != nil ? stage_error.localizedDescription.UTF8String
                                        : "unknown");
            [files removeItemAtURL:scratch error:nil];
            return;
        }
        NSError* replace_error = nil;
        if (! [[NSFileManager defaultManager] replaceItemAtURL:url
                                                 withItemAtURL:staged
                                                backupItemName:nil
                                                       options:0
                                              resultingItemURL:nil
                                                         error:&replace_error]) {
            // `replaceItemAtURL:` needs the destination to exist; the first
            // publication of a new archive is an ordinary move.
            NSError* move_error = nil;
            if (! [[NSFileManager defaultManager] moveItemAtURL:staged toURL:url
                                                          error:&move_error]) {
                LOG_INFO("metal pipeline archive could not be published: %s",
                         move_error != nil ? move_error.localizedDescription.UTF8String
                                           : "unknown");
                [[NSFileManager defaultManager] removeItemAtURL:staged error:nil];
                return;
            }
        }
        m_archive_published.fetch_add(1, std::memory_order_relaxed);
    }

    /// Lets everything already queued finish. Only a test needs this; the
    /// renderer never waits for the archive.
    void waitForArchiveWrites()
    {
        // Drained first, not polled first. The additions are what schedule the
        // writes, so a pending count read before they have run is a count of
        // nothing and would let this return before any write existed.
        dispatch_sync(m_archive_queue, ^{
        });
        for (int attempt = 0; attempt < 600; ++attempt) {
            if (m_archive_writes_pending.load(std::memory_order_relaxed) == 0) break;
            std::this_thread::sleep_for(std::chrono::milliseconds(10));
        }
        dispatch_sync(m_archive_queue, ^{
        });
    }

    /// A ceiling on what one process contributes. A user who never stops
    /// switching wallpapers must not be able to grow this file without limit;
    /// the ones that do not fit are compiled, which is what happened before any
    /// of this existed.
    static constexpr std::size_t kMaxArchivedPipelines = 256;

    /// How many wallpapers' stores stay open at once. Two displays is the case
    /// this exists for; the rest is headroom for switching between them.
    static constexpr std::size_t kMaxArchiveStores = 8;

    mutable std::mutex                        m_mutex;
    std::unordered_map<uint64_t, DeviceEntry> m_devices;
    std::unordered_map<ArchiveId, ArchiveEntry, ArchiveIdHash> m_archives;
    std::unordered_map<ArchiveId, uint64_t, ArchiveIdHash>     m_archive_write_generations;
    std::deque<ArchiveId>                                      m_archive_order;
    /// Hands out `ArchiveEntry::identity`. Guarded by `m_mutex`.
    uint64_t                                                   m_archive_identities { 0 };
    std::atomic<uint64_t>                     m_compiles { 0 };
    dispatch_queue_t                          m_archive_queue { nullptr };
    std::atomic<uint64_t>                     m_archive_collected { 0 };
    std::atomic<uint64_t>                     m_archive_published { 0 };
    std::atomic<uint64_t>                     m_archive_writes_pending { 0 };
#ifdef WESCENE_BUILD_TESTS
    bool                                      m_archive_queue_suspended { false };
#endif
    /// Names each write's scratch file. Touched only on `m_archive_queue`.
    uint64_t                                  m_archive_scratch_serial { 0 };
};

bool FoldsOnLeft(std::string_view name)
{
    return name == G_VP || name == G_MVP || name == G_ETVP;
}

bool FoldsOnRight(std::string_view name)
{
    // The inverse of a folded matrix folds on the other side.
    return name == G_MVPI || name == G_ETVPI;
}

/// `WALLPAPER_MACHINE_FEEDBACK_COPIES=1` makes every feedback copy as a copy,
/// so a power comparison can measure the texture trade against it in one
/// binary. A measurement switch only: both ways draw the same bytes. Read
/// once, like the other A/B switches.
/// Whether targets that are never alive at once share an image. On by
/// default; `WALLPAPER_MACHINE_METAL_TARGET_SHARING=0` turns it off for an A/B
/// or to read every target's own pixels after a frame.
std::atomic<bool>& TargetSharingSwitch()
{
    static std::atomic<bool> enabled { [] {
        const char* value = std::getenv("WALLPAPER_MACHINE_METAL_TARGET_SHARING");
        return value == nullptr || std::string_view(value) != "0";
    }() };
    return enabled;
}

/// Whether a pass that samples a scene video may be reused while the video's frame is the
/// one it drew, and a frame that imported no video frame may skip its present. On by
/// default; `WALLPAPER_MACHINE_VIDEO_REUSE=0` redraws every such pass and presents every
/// frame of a scene with a video, for an A/B in one binary. Both ways draw the same bytes.
/// Read once, like the other A/B switches; a graph takes the value it was compiled with.
std::atomic<bool>& VideoReuseSwitch()
{
    static std::atomic<bool> enabled { [] {
        const char* value = std::getenv("WALLPAPER_MACHINE_VIDEO_REUSE");
        return value == nullptr || std::string_view(value) != "0";
    }() };
    return enabled;
}

/// Whether a pass that reads the audio spectrum may be reused while the spectrum arrays it
/// binds hold the bands it drew (silence, above all, which is all zeros). On by default;
/// `WALLPAPER_MACHINE_AUDIO_REUSE=0` redraws every such pass on every frame, for an A/B in one
/// binary. Both ways draw the same bytes. Read once, like the other A/B switches; a graph takes
/// the value it was compiled with.
std::atomic<bool>& AudioReuseSwitch()
{
    static std::atomic<bool> enabled { [] {
        const char* value = std::getenv("WALLPAPER_MACHINE_AUDIO_REUSE");
        return value == nullptr || std::string_view(value) != "0";
    }() };
    return enabled;
}

/// Whether a pass whose only per-frame input is camera parallax (`kParallax`) may be reused
/// while its parallax position and model offset are unchanged. On by default;
/// `WALLPAPER_MACHINE_PARALLAX_REUSE=0` redraws every such pass on every frame, for an A/B in
/// one binary. Both ways draw the same bytes. Read once, like the other A/B switches; a graph
/// takes the value it was compiled with.
std::atomic<bool>& ParallaxReuseSwitch()
{
    static std::atomic<bool> enabled { [] {
        const char* value = std::getenv("WALLPAPER_MACHINE_PARALLAX_REUSE");
        return value == nullptr || std::string_view(value) != "0";
    }() };
    return enabled;
}

/// Whether a pass drawn through a layer-local or effect camera folds into its reuse sample only
/// the transforms and cameras its program's read uniforms are derived from
/// (`IShaderValueUpdater::TransformInputs`), so a layer that moves or a camera that shakes
/// leaves a still effect chain reusable. On unless `WALLPAPER_MACHINE_LAYER_LOCAL_SIGNATURES=0`.
///
/// A pass reused that way holds exactly the pixels drawing it gives, but where the scene's objects
/// are drawn in their own order (a layer reads another's picture, sorted transparency) its layer's
/// buffers sit between two draws into the scene's image. Left out, they let those draws share one
/// render pass that drawing them splits in two, and an Apple GPU can then blend a later draw one
/// level apart in a texel (an M5 Pro did, in a few frames of a scene with bone-attached layers).
/// That one-level difference is accepted for the GPU time the reuse saves. Read once, like the
/// other A/B switches; a graph takes the value it was compiled with.
std::atomic<bool>& LayerLocalSignaturesSwitch()
{
    static std::atomic<bool> enabled { [] {
        const char* value = std::getenv("WALLPAPER_MACHINE_LAYER_LOCAL_SIGNATURES");
        return value == nullptr || std::string_view(value) != "0";
    }() };
    return enabled;
}

/// Whether a frame's copy of rewritten geometry into its slot leaves out what the slot holds
/// already (see `uploadDynamicMesh`). On by default;
/// `WALLPAPER_MACHINE_PARTICLE_UPLOAD_DELTA=0` copies everything every frame, for an A/B in one
/// binary. Both ways the draw reads the same bytes. Read once, like the other A/B switches.
std::atomic<bool>& DynamicUploadDeltaSwitch()
{
    static std::atomic<bool> enabled { [] {
        const char* value = std::getenv("WALLPAPER_MACHINE_PARTICLE_UPLOAD_DELTA");
        return value == nullptr || std::string_view(value) != "0";
    }() };
    return enabled;
}

bool FeedbackCopiesForcedByEnvironment()
{
    static const bool forced = [] {
        const char* value = std::getenv("WALLPAPER_MACHINE_FEEDBACK_COPIES");
        return value != nullptr && value[0] != '\0' && std::string_view(value) != "0";
    }();
    return forced;
}

/// Whether a present asks its drawable to report when it was shown, while the
/// renderer counters are on. On by default; `WALLPAPER_MACHINE_PRESENT_FEEDBACK=0`
/// leaves the reports out, so a comparison can measure what they cost. Counting
/// off, no report is asked for either way. Read once, like the other switches.
bool PresentFeedbackEnabled()
{
    static const bool enabled = [] {
        const char* value = std::getenv("WALLPAPER_MACHINE_PRESENT_FEEDBACK");
        return value == nullptr || std::string_view(value) != "0";
    }();
    return enabled;
}

/// Whether a present holds the frame on screen for the frame clock's hold
/// (`SetPresentHold`) before the next one replaces it, so a ceiling below the
/// display's rate shows its frames an even number of refreshes apart. On by
/// default; `WALLPAPER_MACHINE_VSYNC_PACING=0` presents every frame at the next
/// refresh, for an A/B in one binary. Either way the frames hold the same pixels.
std::atomic<bool>& PresentPacingSwitch()
{
    static std::atomic<bool> enabled { [] {
        const char* value = std::getenv("WALLPAPER_MACHINE_VSYNC_PACING");
        return value == nullptr || std::string_view(value) != "0";
    }() };
    return enabled;
}

/// Whether a render pass opened by a draw that provably writes every texel of its target
/// clears the target instead of loading it. On by default;
/// `WALLPAPER_MACHINE_OVERWRITE_LOAD_ELISION=0` keeps every load, so a power comparison can
/// measure the saving in one binary. Both ways draw the same bytes.
std::atomic<bool>& OverwriteLoadElisionSwitch()
{
    static std::atomic<bool> enabled { [] {
        const char* value = std::getenv("WALLPAPER_MACHINE_OVERWRITE_LOAD_ELISION");
        return value == nullptr || std::string_view(value) != "0";
    }() };
    return enabled;
}

/// Whether a copy whose source is afterwards only read, and then written afresh, gives way to a
/// trade of the two names' textures once the source's last reader has been encoded (a motion
/// blur's history copy, the bloom result copied back into the scene's image). On by default;
/// `WALLPAPER_MACHINE_COPY_TRADES=0` makes every such copy as a copy, for an A/B in one binary.
/// Both ways draw the same bytes. Read when a graph is compiled.
std::atomic<bool>& CopyTradesSwitch()
{
    static std::atomic<bool> enabled { [] {
        const char* value = std::getenv("WALLPAPER_MACHINE_COPY_TRADES");
        return value == nullptr || std::string_view(value) != "0";
    }() };
    return enabled;
}

std::atomic<bool>& ProgrammableBlendingSwitch()
{
    static std::atomic<bool> enabled { [] {
        const auto* value = std::getenv("WALLPAPER_MACHINE_PROGRAMMABLE_BLENDING");
        return value == nullptr || std::string_view(value) != "0";
    }() };
    return enabled;
}

std::atomic<bool>& ColorDescriptorReuseSwitch()
{
    static std::atomic<bool> enabled { [] {
        const char* value = std::getenv("WALLPAPER_MACHINE_COLOR_DESCRIPTOR_REUSE");
        return value == nullptr || std::string_view(value) != "0";
    }() };
    return enabled;
}

/// Whether a depth or multisampled colour attachment is left unstored when no later pass of the
/// frame, nor the next frame, reads what it holds. On by default;
/// `WALLPAPER_MACHINE_ATTACHMENT_STORE_ELISION=0` stores them all, for an A/B in one binary.
std::atomic<bool>& AttachmentStoreElisionSwitch()
{
    static std::atomic<bool> enabled { [] {
        const char* value = std::getenv("WALLPAPER_MACHINE_ATTACHMENT_STORE_ELISION");
        return value == nullptr || std::string_view(value) != "0";
    }() };
    return enabled;
}

/// Whether a draw that, with the frame's uniforms, writes alpha 0 over finite colour under a blend
/// that keeps the destination there is left out (a layer faded out to nothing). On by default;
/// `WALLPAPER_MACHINE_SKIP_NOOP_DRAWS=0` draws it, for an A/B in one binary. Both ways draw the
/// same bytes.
std::atomic<bool>& NoopDrawSkipSwitch()
{
    static std::atomic<bool> enabled { [] {
        const char* value = std::getenv("WALLPAPER_MACHINE_SKIP_NOOP_DRAWS");
        return value == nullptr || std::string_view(value) != "0";
    }() };
    return enabled;
}

std::atomic<bool>& SceneOpeningReuseSwitch()
{
    static std::atomic<bool> enabled { [] {
        const char* value = std::getenv("WALLPAPER_MACHINE_SCENE_OPENING_REUSE");
        return value == nullptr || std::string_view(value) != "0";
    }() };
    return enabled;
}

std::atomic<bool>& EmptyDrawSkipSwitch()
{
    static std::atomic<bool> enabled { [] {
        const char* value = std::getenv("WALLPAPER_MACHINE_SKIP_EMPTY_DRAWS");
        return value == nullptr || std::string_view(value) != "0";
    }() };
    return enabled;
}

/// SDR display framing's saved setting (`SetMetalSceneDisplayFramingEnabled`), as the host last
/// set it. Off by default: drawing the whole canvas-cover raster is what every SDR scene has
/// drawn, and the window is not byte-identical to it.
std::atomic<bool> g_sdr_display_framing { false };

/// `WALLPAPER_MACHINE_SDR_FRAMING`, read once: `1` frames whatever the setting says, `0` never
/// frames, anything else (-1) follows the setting. For an A/B in one binary.
std::atomic<int>& SdrDisplayFramingOverride()
{
    static std::atomic<int> forced { [] {
        const char* value = std::getenv("WALLPAPER_MACHINE_SDR_FRAMING");
        if (value == nullptr) return -1;
        const std::string_view text(value);
        return text == "1" ? 1 : text == "0" ? 0 : -1;
    }() };
    return forced;
}

/// Whether an SDR Display-resolution scene draws only the window of its canvas-cover raster
/// the composition reads (`render::SceneRasterWindow`): the override, else the setting. The
/// picture differs from the whole raster's within a screen-space effect's reach of the
/// output's edges, and by single levels where the GPU rasterizes the shifted picture to other
/// sub-pixel positions. A running scene takes a change at its next draw.
bool SdrRasterWindowEnabled()
{
    const int forced = SdrDisplayFramingOverride().load(std::memory_order_relaxed);
    return forced >= 0 ? forced == 1 : g_sdr_display_framing.load(std::memory_order_relaxed);
}

/// Whether a clear only hidden passes would read (a layer a script hides keeps its effect buffers
/// in the graph), and a copy made only for draws after it (a hidden lens's copy of the scene), is
/// left out while no pass that reads it draws. On by default;
/// `WALLPAPER_MACHINE_HIDDEN_LAYER_WORK=0` makes them every frame, for an A/B in one binary.
/// Both ways draw the same bytes. Read when a plan is built.
std::atomic<bool>& HiddenLayerWorkSwitch()
{
    static std::atomic<bool> enabled { [] {
        const char* value = std::getenv("WALLPAPER_MACHINE_HIDDEN_LAYER_WORK");
        return value == nullptr || std::string_view(value) != "0";
    }() };
    return enabled;
}

/// Colour formats a blend that keeps the destination (`Cs * 0 + Cd * 1`) gives back bit for bit:
/// eight bits per channel, linear. Every stored value survives the trip through the blender's
/// arithmetic and back; an sRGB format's decode and encode, a wider format's precision and a
/// float format's signed zeros and NaNs are not relied on.
bool BlendKeepsTexelsExactly(MTLPixelFormat format)
{
    return format == MTLPixelFormatRGBA8Unorm || format == MTLPixelFormatBGRA8Unorm;
}

/// Every render-target key the graph's passes name, read or written, resolved through the
/// alias table: what `ReferencedRenderTargets` gives once the graph is lowered, known before
/// the targets are sized.
std::unordered_set<std::string> GraphRenderTargets(const Scene& scene, const rg::RenderGraph& graph)
{
    std::unordered_set<std::string> keys;
    keys.insert(scene.ResolveRenderTargetName(SpecTex_Default));
    const auto add = [&](const std::string& name) {
        if (! name.empty()) keys.insert(scene.ResolveRenderTargetName(name));
    };
    for (const auto id : graph.topologicalOrder()) {
        const auto* pass = graph.getPass(id);
        if (const auto* draw = dynamic_cast<const rg::DrawPass*>(pass)) {
            add(draw->desc().output);
            for (const auto& texture : draw->desc().textures) add(texture);
        } else if (const auto* copy = dynamic_cast<const rg::CopyPass*>(pass)) {
            add(copy->desc().src);
            add(copy->desc().dst);
        } else if (const auto* clear = dynamic_cast<const rg::ClearPass*>(pass)) {
            add(clear->desc().result);
        }
    }
    return keys;
}

/// Bytes one texel of a render target takes, for the encode counters.
uint64_t TexelBytes(MTLPixelFormat format)
{
    switch (format) {
    case MTLPixelFormatR8Unorm: return 1;
    case MTLPixelFormatRG8Unorm:
    case MTLPixelFormatR16Float:
    case MTLPixelFormatR16Unorm: return 2;
    case MTLPixelFormatRGBA16Float:
    case MTLPixelFormatRGBA16Unorm:
    case MTLPixelFormatRG32Float: return 8;
    case MTLPixelFormatRGBA32Float: return 16;
    default: return 4;
    }
}

/// Bytes of an image's first level, every sample counted, for the encode counters.
uint64_t ImageLevelBytes(id<MTLTexture> texture)
{
    if (texture == nil) return 0;
    return uint64_t(texture.width) * texture.height * std::max<NSUInteger>(1, texture.sampleCount) *
           TexelBytes(texture.pixelFormat);
}

/// Colour formats every texel of which is finite, so a blend factor of zero times what a texel
/// held is zero. A float format may hold an infinity or NaN that zero does not cancel.
bool HoldsOnlyFiniteValues(MTLPixelFormat format)
{
    switch (format) {
    case MTLPixelFormatR8Unorm:
    case MTLPixelFormatRG8Unorm:
    case MTLPixelFormatRGBA8Unorm:
    case MTLPixelFormatRGBA8Unorm_sRGB:
    case MTLPixelFormatBGRA8Unorm:
    case MTLPixelFormatBGRA8Unorm_sRGB:
    case MTLPixelFormatRGB10A2Unorm:
    case MTLPixelFormatBGR10A2Unorm:
    case MTLPixelFormatR16Unorm:
    case MTLPixelFormatRG16Unorm:
    case MTLPixelFormatRGBA16Unorm:
        return true;
    default:
        return false;
    }
}

/// GPU labels (`WALLPAPER_MACHINE_GPU_LABELS`): off (unset or `0`), on (any other value), or
/// `split`, which also gives every pass a render pass of its own.
enum class GpuLabelMode : uint8_t
{
    Off,
    On,
    Split,
};

std::atomic<GpuLabelMode>& GpuLabelSwitch()
{
    static std::atomic<GpuLabelMode> mode { [] {
        const char* value = std::getenv("WALLPAPER_MACHINE_GPU_LABELS");
        if (value == nullptr || value[0] == '\0' || std::string_view(value) == "0") return GpuLabelMode::Off;
        return std::string_view(value) == "split" ? GpuLabelMode::Split : GpuLabelMode::On;
    }() };
    return mode;
}

/// Whether the frame's command buffer and every encoder in it are named after the passes they
/// run, so Instruments' Metal System Trace attributes GPU time to a pass, its target and the
/// layer it draws. A diagnostic, off by default and read once: off, no label is built or set.
bool GpuLabelsEnabled() { return GpuLabelSwitch().load(std::memory_order_relaxed) != GpuLabelMode::Off; }

/// With `split`, passes that would share a render pass each get their own, so the trace times
/// every draw apart; each then loads and stores its target, which the total includes. The
/// pictures are the same either way.
bool GpuLabelsSplitPasses()
{
    return GpuLabelSwitch().load(std::memory_order_relaxed) == GpuLabelMode::Split;
}

/// A short name of a render target format, for the GPU labels.
std::string PixelFormatLabel(MTLPixelFormat format)
{
    switch (format) {
    case MTLPixelFormatR8Unorm: return "r8";
    case MTLPixelFormatRG8Unorm: return "rg8";
    case MTLPixelFormatRGBA8Unorm: return "rgba8";
    case MTLPixelFormatRGBA8Unorm_sRGB: return "rgba8srgb";
    case MTLPixelFormatBGRA8Unorm: return "bgra8";
    case MTLPixelFormatBGRA8Unorm_sRGB: return "bgra8srgb";
    case MTLPixelFormatR16Float: return "r16f";
    case MTLPixelFormatRG16Float: return "rg16f";
    case MTLPixelFormatRGBA16Float: return "rgba16f";
    case MTLPixelFormatRGB10A2Unorm: return "rgb10a2";
    case MTLPixelFormatDepth32Float: return "d32f";
    default: return "fmt" + std::to_string(static_cast<unsigned long>(format));
    }
}

/// The layer a pass belongs to, " [<layer name> #<id>]" (an effect pass names the layer whose
/// chain it is in), or nothing when it has none.
std::string GpuPassOwnerLabel(const ScenePassDescription& desc)
{
    SceneNode* owner = desc.visibility_node != nullptr ? desc.visibility_node
                       : desc.node != nullptr          ? desc.node
                                                       : desc.sort_owner;
    if (owner == nullptr) return {};
    return " [" + owner->Name() + " #" + std::to_string(owner->ID()) + "]";
}

/// "<shader or step> -> <target key> <W>x<H> <format>[ x<samples>] [<layer name> #<id>]": what
/// a pass draws, where, and for which layer. Built when the pass table changes, never per frame.
std::string GpuPassLabel(const ScenePassDescription& desc, id<MTLTexture> target)
{
    std::string label = desc.kind == MetalPassKind::Copy
                            ? "copy " + desc.source_key + " -> " + desc.target_key
                            : desc.name + " -> " + desc.target_key;
    if (target != nil) {
        label += " " + std::to_string(target.width) + "x" + std::to_string(target.height) + " " +
                 PixelFormatLabel(target.pixelFormat);
        if (desc.samples > 1) label += " x" + std::to_string(desc.samples);
    }
    return label + GpuPassOwnerLabel(desc);
}

/// Where the label of a render pass that many draws share is cut, so a trace's rows stay
/// readable (thirty particle systems on the scene would otherwise name them all).
constexpr std::size_t kGpuLabelLimit = 250;

/// The label of a render pass that `first` opened and the passes `joined` (indices into
/// `short_labels`, each "<shader> [<layer>]") were drawn into after it: "[<n> passes] <first>
/// + <shader> [<layer>] x<count>, ...", runs of one draw counted, cut at `kGpuLabelLimit`.
std::string GpuJoinedLabel(const std::string& first, const std::vector<std::size_t>& joined,
                           const std::vector<std::string>& short_labels)
{
    std::string label = "[" + std::to_string(joined.size() + 1) + " passes] " + first + " +";
    for (std::size_t k = 0; k < joined.size();) {
        const std::string& name = joined[k] < short_labels.size() ? short_labels[joined[k]] : first;
        std::size_t run = 1;
        while (k + run < joined.size() && joined[k + run] < short_labels.size() &&
               short_labels[joined[k + run]] == name)
            ++run;
        std::string entry = " " + name + (run > 1 ? " x" + std::to_string(run) : "");
        if (label.size() + entry.size() > kGpuLabelLimit) {
            label += " ... " + std::to_string(joined.size() - k) + " more";
            break;
        }
        label += entry + (k + run < joined.size() ? "," : "");
        k += run;
    }
    return label;
}

/// `text` as an encoder or command buffer label. Instruments records no label that holds a
/// character outside ASCII (it shows "Render Command <n>" instead), and layer names often do,
/// so each run of other bytes becomes one '?'.
NSString* GpuLabel(std::string text)
{
    std::size_t out = 0;
    for (std::size_t in = 0; in < text.size(); ++in) {
        const auto byte = static_cast<unsigned char>(text[in]);
        if (byte < 0x80) {
            text[out++] = static_cast<char>(byte);
        } else if (out == 0 || text[out - 1] != '?') {
            text[out++] = '?';
        }
    }
    text.resize(out);
    return [NSString stringWithUTF8String:text.c_str()];
}

} // namespace

void SetMetalSceneDisplayFramingEnabled(bool enabled)
{
    g_sdr_display_framing.store(enabled, std::memory_order_relaxed);
}

bool MetalSceneDisplayFramingEnabled()
{
    return g_sdr_display_framing.load(std::memory_order_relaxed);
}

MetalPipelineArchiveStatus MetalPipelineArchiveStatusForDiagnostics()
{
    return MetalProgramCache::shared().archiveStatus();
}

bool MetalDeviceAvailable()
{
    @autoreleasepool {
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        return device != nil;
    }
}

struct MetalRender::Impl
{
    // ---- device
    id<MTLDevice>         device { nil };
    id<MTLCommandQueue>   queue { nil };
    CAMetalLayer*         layer { nil };
    std::unique_ptr<MetalDisplayOutput> display_output;
    std::function<MetalDisplayCharacteristics(uint32_t)> display_characteristics;
    std::function<void()> display_changed;
    bool composition_linear {false};
    bool display_hdr_output_allowed {true};
    uint32_t display_id {0};
    bool linear_border_valid {false};
    std::array<float,3> linear_border_source {};
    std::array<float,3> linear_border_value {};
    dispatch_semaphore_t  inflight { nullptr };
    NSUInteger            frame_slot { 0 };
    bool                  inited { false };
    std::string           last_error;
    /// Set while a frame's uniforms are written when a value cannot be placed
    /// the way its shader laid it out. The frame is then failed rather than
    /// drawn from a block whose neighbouring members may have been overwritten.
    std::string           uniform_error;
    /// This surface's regenerable compile cache, set with its scene. Empty
    /// until a host supplies one, and empty means no archive at all.
    std::string           pipeline_archive_root;

    // ---- presentation
    /// One full-target textured-quad pipeline per destination colour format.
    /// The drawable's format is built when presentation is, and a scaled copy's
    /// destination format at compile: a pipeline is never created inside a
    /// frame, because creating one blocks on the shader compiler.
    std::unordered_map<uint32_t, id<MTLRenderPipelineState>> present_pipelines;
    id<MTLLibrary>             present_library { nil };
    id<MTLBuffer>              present_vertices { nil };
    id<MTLBuffer>              present_vertices_flipped { nil };
    id<MTLSamplerState>        present_sampler { nil };
    /// Copies a scene target into another of its size and format texel for
    /// texel, as the first draw of a render pass. Built with the graph like
    /// every other pipeline, and kept, like them, across surface resets.
    std::unordered_map<uint32_t, id<MTLRenderPipelineState>> scene_copy_pipelines;
    MTLPixelFormat             drawable_format { MTLPixelFormatBGRA8Unorm };

    // ---- host services
    MetalPosterCapture poster;
    /// The blurred copy "Fit with blurred backdrop" fills the bars with. Holds nothing in any
    /// other mode.
    MetalBackdrop      backdrop;
    /// The full-size picture MetalFX makes of a scene drawn below full resolution, while
    /// upscaling is on. Holds nothing otherwise.
    MetalUpscaler      upscaler;
    MetalVideoTextures video;
    /// Whether the graph currently compiled has produced a frame. A poster
    /// composed before that would publish an empty image as the wallpaper.
    bool               frame_drawn { false };
    /// The last composition that actually reached the layer, and scratch for
    /// the frame being decided. A frame whose passes were all reused and whose
    /// composition inputs match takes no drawable and presents nothing.
    render::UnchangedPresentGate present_gate;
    render::PresentationKey      present_key;

    // ---- host configuration
    uint32_t             output_width { 0 };
    uint32_t             output_height { 0 };
    double               display_scale_factor { 1.0 };
    WallpaperScalingMode scaling_mode { WallpaperScalingMode::NONE };
    double               scaling_factor { 1.0 };
    WallpaperFraming     framing {};
    /// Same lifetime as the graph's existing node pointers; used only by
    /// event-delivered layout setters while that graph is ready.
    Scene*               framing_scene {nullptr};
    bool                 horizontal_flip { false };
    bool                 video_paused { false };
    float                video_rate { 1.0f };
    RendererCounters*    counters { nullptr };
    /// Lock-free allocation and output gauges updated only on structural
    /// transitions (graph compile, target resize, dynamic buffer growth,
    /// backdrop/upscaler allocation change, display output change).
    std::atomic<uint64_t>              render_target_bytes_gauge { 0 };
    std::atomic<uint64_t>              geometry_buffer_bytes_gauge { 0 };
    std::shared_ptr<std::atomic<bool>> edr_active_gauge {
        std::make_shared<std::atomic<bool>>(false)
    };
    uint64_t core_target_bytes { 0 };
    uint64_t aux_target_bytes { 0 };
    /// Counts what the display did with the frames presented while counting is
    /// on. Shared with every drawable's report, which can arrive after this
    /// renderer is gone; `armed` and `feedback_display` belong to the render thread.
    std::shared_ptr<PresentFeedback> present_feedback { std::make_shared<PresentFeedback>() };
    bool                 present_feedback_armed { false };
    uint32_t             present_feedback_display { 0 };
    /// How long the frame on screen stays before the next present replaces it,
    /// in seconds; 0 presents at the next refresh. Set by the frame clock's owner.
    double               present_hold { 0.0 };
#ifdef WESCENE_BUILD_TESTS
    /// What the last present asked for, and how many presents held.
    double               last_present_hold { 0.0 };
    uint64_t             held_presents { 0 };
#endif
    /// The raster extent the last size resolve produced: the authored canvas
    /// through the internal render scale, which is what screen-space shader
    /// inputs have to describe.
    uint32_t             raster_width { 0 };
    uint32_t             raster_height { 0 };
    /// SDR display framing: the window of its canvas-cover raster a framed SDR scene draws
    /// (`render::SceneRasterWindow`), which its targets are sized from and the composition
    /// places. Empty for an unframed or HDR scene.
    render::SceneRasterWindow raster_window {};
    /// The multiple the window keeps (`render::ScreenBoundWindowAlignment`) for the
    /// screen-sized targets the compiled graph names; zero frames nothing.
    uint32_t             raster_window_alignment { 0 };
    /// A layout the window no longer holds, or one that would frame an unframed scene or
    /// unframe a framed one: the next draw sizes the targets again before it draws.
    bool                 raster_window_stale { false };
    /// Set once the picture has been moved off the centre: windows planned from then on
    /// leave room for any further move, so a drag does not resize the targets every step.
    bool                 raster_window_headroom { false };
    /// `sdrRasterWindowApplies` when the window was last planned or moved. A draw that finds
    /// it changed (the setting, or MetalFX taking the upscale) plans the window again.
    bool                 raster_window_applies { false };
    /// The SDR framing setting as this compile or draw read it, once: the setting can flip
    /// on another thread, and every decision of one plan must see the same value.
    bool                 sdr_window_enabled { false };

    struct SortedDraw {
        SceneNode* owner { nullptr };
        std::size_t authored_order { 0 };
        std::size_t history { 0 };
        float depth { 0 };
        bool marked { false };
    };
    std::vector<SortedDraw> sorted_draws;
    std::vector<SortedDraw> sorted_scratch;
    std::vector<std::vector<std::size_t>> sorted_owner_passes;
    std::vector<std::vector<std::size_t>> reflected_owner_passes;
    std::vector<std::size_t> sorted_owner_rank;
    std::unordered_set<std::string> sorting_sample_targets;
    std::vector<std::size_t> sorting_slots;
    std::vector<std::size_t> reflected_sorting_slots;
    std::vector<std::size_t> sorting_history_slots;
    std::vector<std::weak_ptr<SceneNode>> sorting_history;
    std::vector<std::size_t> execution_order;
    std::vector<std::size_t> execution_rank;
    linalg::Vector3f sorting_direction { 0, 0, 0 };
    bool sorting_direction_valid { false };
    void compileDrawOrder(Scene& scene);
    void refreshDrawOrder(Scene& scene);
    void refreshOrderedLoads(Scene& scene);
    void refreshTradeOrder();
    bool ownerLocalTarget(const std::string& key, SceneNode* owner) const;
    std::size_t passAt(std::size_t position) const {
        return execution_order.empty() ? position : execution_order[position];
    }
    std::size_t rankOf(std::size_t pass) const {
        return execution_rank.empty() ? pass : execution_rank[pass];
    }

    // ---- compiled graph
    using TextureSlotBinding = MetalRenderTextureSlotBinding;

    /// Where one uniform write of a program lands, resolved once.
    ///
    /// A program's writes arrive in the same order every frame -- its defaults,
    /// its constants, then the value updater's -- so the n-th write of a frame
    /// is looked up by position and its name only compared, instead of hashed
    /// into the reflection for every value of every pass of every frame. A
    /// write whose name differs from the one remembered at its position is
    /// resolved again, so a sequence that changes costs a lookup, never a
    /// wrong offset. The member is a copy, so nothing here outlives the
    /// reflection it came from.
    struct UniformWriteSlot
    {
        std::string        name;
        bool               present { false };
        bool               bones { false };
        /// 0: no clip-space fold, 1: folded on the left, 2: on the right.
        uint8_t            fold { 0 };
        MetalUniformMember member {};
    };

    /// One material's second program: the same author shader translated to
    /// sample a video slot's NV12 planes instead of one pre-converted image.
    ///
    /// Everything here is built with the graph, never inside a frame. `ready`
    /// false means this material keeps converting, which is exactly what it did
    /// before the variant existed and is never a reason to fail a draw.
    struct VideoPlaneDraw
    {
        bool                            ready { false };
        /// Material texture slot the variant samples as planes.
        std::size_t                     slot { 0 };
        id<MTLRenderPipelineState>      pipeline { nil };
        std::map<uint32_t, id<MTLRenderPipelineState>> sample_pipelines;
        MetalShaderReflection           reflection;
        int                             vertex_uniform_slot { -1 };
        int                             fragment_uniform_slot { -1 };
        uint32_t                        uniform_size { 0 };
        std::vector<TextureSlotBinding> texture_slots;
        /// Where the chroma plane and its own sampler go.
        TextureSlotBinding              chroma;
        /// Linear-filtered, with the author's own wrap modes: the chroma plane
        /// is half resolution and the pre-converted path upsamples it linearly,
        /// so reproducing that filter is what keeps the two paths comparable.
        id<MTLSamplerState>             chroma_sampler { nil };
        std::string                     range_uniform;
        std::string                     matrix_uniform;
        std::string                     uv_transform_uniform;
        std::string                     uv_offset_uniform;
        /// One uniform buffer per in-flight frame, sized to this variant's own
        /// block.
        ///
        /// Its own storage rather than a slice of the shared ring, because the
        /// variant arrives after the ring was sized: the two programs have
        /// different blocks -- the variant carries the colour constants the
        /// ordinary one has no member for -- and re-cutting every pass's offset
        /// mid-session to make room would move storage the current frame is
        /// already writing into.
        std::vector<id<MTLBuffer>>      uniform_ring;
        /// This program's writes, by position.
        std::vector<UniformWriteSlot>   uniform_writes;
    };

    /// How far the optional variant of one pass has got.
    ///
    /// `Idle` is what every pass is in while the feature is off, and the state
    /// nothing has been spent in. `Refused` is remembered: a variant this pass
    /// cannot use is not reconsidered every frame.
    enum class VariantBuild : uint8_t
    {
        Idle = 0,
        Building = 1,
        Ready = 2,
        Refused = 3,
    };

    /// What one frame slot's index storage holds: the first `bytes` of the index array whose
    /// content revision is `revision` (see `SceneIndexArray::ContentRevision`).
    struct IndexSlotContent {
        uint64_t    revision { 0 };
        std::size_t bytes { 0 };
    };

    struct SharedGeometry {
        std::shared_ptr<const void> owner;
        std::vector<id<MTLBuffer>> vertices;
        std::vector<std::vector<id<MTLBuffer>>> vertex_rings;
        id<MTLBuffer> index {nil};
        std::vector<id<MTLBuffer>> index_ring;
        std::vector<uint64_t> uploaded_generation;
        std::vector<IndexSlotContent> index_content;
    };
    using GeometryKey = std::tuple<uintptr_t, std::size_t, bool, bool>;
    std::map<GeometryKey, std::weak_ptr<SharedGeometry>> shared_geometry;

    struct PreparedPass
    {
        MetalPassKind kind { MetalPassKind::Unsupported };
        std::size_t   description_index { 0 };

        // draw state
        id<MTLRenderPipelineState>         fetch_pipeline { nil };
        std::optional<std::size_t>         fetch_reader;
        bool                               fetch_active { false };
        bool                               fetch_quad { false };
        id<MTLRenderPipelineState>         pipeline { nil };
        std::map<uint32_t, id<MTLRenderPipelineState>> sample_pipelines;
        MetalShaderReflection              reflection;
        int                                vertex_uniform_slot { -1 };
        int                                fragment_uniform_slot { -1 };
        uint32_t                           uniform_size { 0 };
        uint32_t                           uniform_offset { 0 };
        /// The ordinary program's writes, by position.
        std::vector<UniformWriteSlot>      uniform_writes;
        std::vector<TextureSlotBinding>    texture_slots;
        /// The plane-sampling variant of this pass, when one was produced.
        VideoPlaneDraw                     video_planes;
        VariantBuild                       variant_build { VariantBuild::Idle };
        /// The translated program this pass draws with, held so the optional
        /// variant can be collected from it long after the graph was compiled.
        std::shared_ptr<const SceneMetalProgram> program;
        /// The vertex layout the ordinary pipeline was built against. The
        /// variant must be built against the identical one: it is the same
        /// author program drawing the same mesh.
        MTLVertexDescriptor*               vertex_descriptor { nil };
        uint64_t                           vertex_layout_id { 0 };
        std::vector<id<MTLSamplerState>>   samplers;
        std::vector<id<MTLBuffer>>         vertex_buffers;
        std::vector<NSUInteger>            vertex_buffer_slots;
        id<MTLBuffer>                      index_buffer { nil };
        uint32_t                           index_count { 0 };
        MTLIndexType                       index_type { MTLIndexTypeUInt16 };
        NSUInteger                         index_element_size { sizeof(uint16_t) };
        std::vector<SceneMesh::DrawRange>  draw_ranges;
        uint32_t                           vertex_count { 0 };
        /// A texture slot the shader samples names nothing: the render graph
        /// found no producer for it (a layer texture whose layer draws no
        /// composite). The step is neither drawn nor cleared, every frame.
        bool                               unproduced_input { false };

        // ---- geometry the runtime rewrites every frame (particles)
        /// True when the mesh behind this pass is dynamic. Everything below is
        /// meaningless otherwise, and `vertex_buffers` / `index_buffer` are
        /// then the single immutable upload made at prepare time.
        bool                               dynamic_mesh { false };
        std::shared_ptr<SharedGeometry>     shared_geometry;
        /// `[vertex array][frame slot]`. One storage per array per in-flight
        /// frame, allocated once at the mesh's declared capacity: the particle
        /// system's maximum count is fixed when the scene is parsed, so this
        /// never has to grow, and writing into the slot the next frame owns is
        /// what keeps the CPU off a buffer the GPU is still reading.
        std::vector<std::vector<id<MTLBuffer>>> dynamic_vertex_rings;
        std::vector<id<MTLBuffer>>         dynamic_index_ring;
        /// The mesh revision each frame slot's storage was filled from, so an
        /// unchanged simulation re-uses what is already there.
        std::vector<uint64_t>              dynamic_uploaded_generation;
        /// The index bytes each frame slot's storage holds, so a pattern that is only ever
        /// extended (particles) is copied once per slot rather than every frame.
        std::vector<IndexSlotContent>      dynamic_index_content;
        /// The layout the pipeline was built against, re-checked on every
        /// upload. A mesh that changes shape after preparation fails the frame
        /// rather than being reinterpreted against the old pipeline.
        std::vector<std::size_t>           dynamic_vertex_strides;
        std::vector<std::size_t>           dynamic_vertex_capacities;
        std::size_t                        dynamic_index_capacity { 0 };
        std::vector<std::vector<SceneVertexArray::SceneVertexAttribute>> dynamic_vertex_attributes;
        /// One entry per material texture slot that names a sprite sheet, copied
        /// from the scene's texture table. The shared value updater advances these and
        /// writes the frame's rotation and translation uniforms; the sheet
        /// itself is one uploaded image (or one per `imageId`), never a
        /// per-frame upload.
        sprite_map_t                       sprites;
        id<MTLDepthStencilState>           depth_stencil { nil };
        bool                               depth_test { false };
        bool                               depth_write { false };

        /// What can be proven when the graph is prepared that this pass's one draw writes
        /// every texel of its target: the shader's coverage facts, the quad it draws, its
        /// blending, culling and depth. The matrix the quad goes through and the image it
        /// lands on are checked when the pass is encoded (`passOverwritesTarget`), with the
        /// last answer kept for the matrix and size it was given.
        struct OverwriteProof
        {
            bool                  candidate { false };
            /// `One`/`Zero` blending rather than none: the target must hold finite values.
            bool                  blends { false };
            /// Byte offset of the position's matrix in this pass's uniform block; -1 when the
            /// position is the vertex input itself.
            int32_t               matrix_offset { -1 };
            MetalQuad             quad {};
            std::array<float, 16> memo_matrix {};
            uint32_t              memo_width { 0 };
            uint32_t              memo_height { 0 };
            bool                  memo_valid { false };
            bool                  memo_covers { false };
        };
        OverwriteProof                     overwrite;

        /// What can be proven when the graph is prepared that this pass's draw leaves its
        /// target as it is whenever a frame's uniforms make its colour's alpha 0: each channel
        /// of the colour, as the shader compiler proved it, a product of uniform members
        /// (`offset` into this pass's uniform block) and constants (`offset` -1), under a blend
        /// that keeps the destination at alpha 0, with no depth write, one sample and the
        /// ordinary program. The values are read each frame (`passLeavesTargetAsIs`).
        struct NoopFactor
        {
            int32_t offset { -1 };
            float   constant { 0.0f };
        };
        struct NoopProof
        {
            bool                                   candidate { false };
            std::array<std::vector<NoopFactor>, 4> channels {};
        };
        NoopProof                          noop;
    };

    /// Where the mesh carries the input a shader's proven position reads, for the proof above.
    struct PositionAttribute
    {
        bool        provided { false };
        std::size_t buffer { 0 };
        std::size_t offset { 0 };
        std::size_t stride { 0 };
        std::string format;
    };
    void prepareOverwriteProof(const ScenePassDescription& desc, PreparedPass& out,
                               const PositionAttribute& position) const;
    /// Whether pass `index`, encoded into `attachment` this frame with its uniforms at
    /// `uniform_base`, writes every texel of it, so its render pass can open with a clear in
    /// place of a load. False whenever any part of the proof is missing.
    bool passOverwritesTarget(std::size_t index, id<MTLTexture> attachment, const uint8_t* uniform_base);

    std::vector<ScenePassDescription>                   descriptions;
    /// Per pass, its `GpuPassLabel` and its "<shader> [<layer>]"; both empty unless
    /// `GpuLabelsEnabled()`.
    std::vector<std::string>                            pass_labels;
    std::vector<std::string>                            pass_short_labels;
    std::vector<PreparedPass>                           prepared;
    uint64_t model_data_upload_bytes {0};
    uint64_t dynamic_vertex_upload_bytes {0};
    uint64_t dynamic_index_upload_bytes {0};
    std::unordered_map<std::string, id<MTLTexture>>     targets;
    // Logical targets remain the single-sample images consumed by copies and shaders.
    // These attachments exist only for targets that actually have an MS writer.
    std::unordered_map<std::string, id<MTLTexture>>     ms_targets;
    std::unordered_map<std::string, uint32_t>           target_samples;
    /// Target keys holding a texture of their own, as opposed to sharing one
    /// with the source a copy was folded onto. Tracked because re-applying the
    /// copy plan at runtime has to know which images to give back and which to
    /// allocate again.
    std::unordered_set<std::string>                     owned_targets;
    /// Targets the reuse table pinned, whose pixels must survive the frame;
    /// they never share an image.
    std::unordered_set<std::string>                     pinned_target_keys;
    /// Depth attachments, keyed by the colour target they belong to. Created
    /// only for targets a pass actually depth-tests, at that target's size
    /// (which already honours renderScale). Post-process passes that do not
    /// depth-test do not get one.
    std::unordered_map<std::string, id<MTLTexture>>     depth_targets;
    std::unordered_map<std::string, id<MTLTexture>>     ms_depth_targets;
    std::unordered_map<uint32_t, id<MTLDepthStencilState>> depth_stencil_states;
    id<MTLDepthStencilState> disabled_depth_stencil { nil };
    /// Every slot of an imported image, in file order. A plain image has one;
    /// a sprite sheet spread over several images has one per sheet, and the
    /// frame's `imageId` chooses between them.
    std::unordered_map<std::string, std::vector<id<MTLTexture>>> images;
    bool cookie_sources_ready { false }, cookie_binding_ready { false }, cookie_projection_read { false };
#ifdef WESCENE_BUILD_TESTS
    uint64_t light_feature_updates { 0 };
    /// The next drawn frame's composition fails, as a failed present pipeline would.
    bool refuse_next_composition { false };
#endif
    const SceneLight* bound_cookie_light { nullptr };
    id<MTLTexture> light_cookie_texture { nil };
    id<MTLSamplerState> light_cookie_sampler { nil };

    // ---- images the runtime replaces while the scene plays
    /// One replaceable image's storage: the same picture in one texture per
    /// in-flight frame, plus what each of those currently holds.
    ///
    /// A ring rather than one texture, and a ring rather than a fresh
    /// allocation per change, for the same reason the dynamic vertex storage is
    /// one: new pixels are written into the slot the next frame owns, never
    /// into an image a queued command buffer is still reading, and a text layer
    /// that re-renders its clock every minute does not allocate a texture every
    /// minute. A size or format change does allocate, and the images it
    /// replaces stay alive as long as the command buffers referencing them do.
    struct RuntimeImageRing
    {
        std::vector<id<MTLTexture>> slots;
        /// The content version each slot holds; zero means "never filled".
        std::vector<uint64_t>       slot_versions;
        /// The newest version seen, which is what the reuse analysis folds in.
        uint64_t                    version { 0 };
        uint32_t                    width { 0 };
        uint32_t                    height { 0 };
        MTLPixelFormat              format { MTLPixelFormatRGBA8Unorm };
        uint32_t                    bytes_per_pixel { 4 };
        /// Non-zero for a block-compressed image: a cover slot stands in for
        /// its cover with the picture its author shipped, which is whatever
        /// the file held, mip chain included.
        uint32_t                    block_bytes { 0 };
        uint32_t                    levels { 1 };
        TextureSample               sample {};
        /// The image uploaded last is a track's cover, not the transparent texel a
        /// cover name holds while nothing plays. A slot that stands in for a layer's
        /// composite shows the cover only while this is set.
        bool                        shows_cover { false };
    };
    std::unordered_map<std::string, RuntimeImageRing> runtime_image_rings;
    /// How many times pixels have actually been written into one of those
    /// rings. Read by tests only; nothing in the draw path consults it.
    uint64_t                                          runtime_image_uploads { 0 };
    /// The runtime-replaceable image keys this graph's materials bind, in the
    /// order they were first seen. Fixed for the life of the graph: what makes
    /// a key replaceable is the scene's own image source, not the frame.
    std::vector<std::string>                          runtime_image_keys;

    std::unordered_map<std::string, id<MTLSamplerState>> samplers;
    std::vector<id<MTLBuffer>> uniform_rings;
    uint32_t                   uniform_ring_size { 0 };
    bool                       graph_ready { false };
    uint32_t                   demand_reasons {
        static_cast<uint32_t>(render::DynamicReason::UnknownInput)
    };
    /// Whether any pass in the compiled graph consumes camera parallax (`kParallax`).
    bool                       has_parallax_pass { false };

    // ---- direct NV12 plane sampling
    /// Where a finished optional pipeline build leaves its result.
    ///
    /// Owned by a shared pointer because the build runs on a queue of its own:
    /// the renderer, its graph and even this object may be gone by the time the
    /// Metal compiler comes back, and the result then lands in a box that
    /// nobody reads instead of in freed memory.
    struct VariantPipelineMailbox
    {
        struct Entry
        {
            std::size_t                description_index { 0 };
            uint64_t                   generation { 0 };
            std::map<uint32_t, id<MTLRenderPipelineState>> pipelines;
            std::string                error;
        };

        std::mutex         mutex;
        std::vector<Entry> ready;
    };
    std::shared_ptr<VariantPipelineMailbox> variant_mailbox {
        std::make_shared<VariantPipelineMailbox>()
    };
    /// Bumped whenever the graph is released, so a build started for a graph
    /// that no longer exists is recognised and dropped.
    uint64_t                   graph_generation { 0 };
    /// What the last frame reported, computed on the thread that owns the state
    /// it is derived from and read by whoever asks. The host asks from its own
    /// thread, and reading the pass table from there would be reading it while
    /// a frame boundary is rewriting it.
    std::atomic<VideoFramePath> reported_path { VideoFramePath::None };
    /// Serial, and created only when the first optional build is asked for: a
    /// run that never turns the feature on never creates it.
    dispatch_queue_t           variant_queue { nullptr };

    /// The setting the current demand plan was built for. A change is applied
    /// at a frame boundary, before anything is imported, because the demand is
    /// what decides whether a conversion is encoded at all.
    bool                       video_planes_applied { false };
    /// Per prepared pass, whether it draws with its plane variant this frame.
    /// Filled after the frame's import, because it depends on the format the
    /// decoder actually produced.
    std::vector<uint8_t>       video_plane_active;
    /// Whether this frame's import took any video frame. A frame that took
    /// none encoded no conversion and changed nothing a video consumer reads.
    bool                       video_imported { false };
    /// `VideoReuseSwitch` as it stood when the reuse table was built: a pass
    /// that samples a video is then reusable while its frame is unchanged,
    /// instead of always redrawn. The table and the present gate read this one
    /// value, so they cannot disagree.
    bool                       video_reuse { false };
    /// Per description, whether its sample folds the audio spectrum its uniforms carry
    /// (`AudioReuseSwitch` as the reuse table was built) instead of the pass counting as
    /// changing on every frame.
    std::vector<uint8_t>       audio_sampled;
    /// Per description, whether its sample folds the parallax state its uniforms carry
    /// (`ParallaxReuseSwitch` as the reuse table was built) instead of the pass counting as
    /// changing on every frame.
    std::vector<uint8_t>       parallax_sampled;
    /// Advanced once per reuse plan. Folded into the sample of an audio pass whose spectrum
    /// cannot be told this frame, so that pass is redrawn rather than reused.
    uint64_t                   audio_unknown_serial { 0 };

    // ---- scene optimisation
    /// The static-reuse analysis, over this backend's own pass list. It is a
    /// class of its own so "which target may be reused" is one rule with one
    /// set of tests; only the resources it governs are Metal's.
    render::StaticSubgraphCache           static_cache;
    std::optional<SceneOpening>            scene_opening;
    std::vector<render::StaticPassSample> static_samples;
    std::vector<uint8_t>                  static_skip;
    /// Each camera's sample digest, taken once per reuse plan: nearly every pass
    /// of a frame draws through the same one or two cameras. Emptied at the start
    /// of every plan, so no frame folds a camera with an earlier frame's matrix.
    mutable std::vector<std::pair<const SceneCamera*, uint64_t>> camera_digests;
    /// Per description, what of the scene's moving state its sample folds besides its own camera
    /// (`LayerLocalSignaturesSwitch`): everything for any pass the updater could not prove
    /// otherwise for, and for every pass while the switch is off.
    std::vector<DrawTransformInputs>      transform_inputs;
    /// One entry per description, in the same order. `None` for anything that
    /// is not a copy.
    std::vector<render::CopyElision>      copy_elision;
    /// Render-target keys that share another key's texture after elision.
    std::unordered_map<std::string, std::string> target_aliases;
    uint64_t                              static_pinned_bytes { 0 };
    uint64_t                              elided_copies { 0 };
    /// Set for the lifetime of a compiled graph: whether the analysis ran at
    /// all. A graph compiled while the setting was off must not start reusing
    /// pixels when the setting is turned on, because nothing sized or pinned
    /// its targets.
    bool                                  optimization_compiled { false };
    /// The setting value the current copy plan, target table and reuse table
    /// were built for. A change is applied on the next frame, at its boundary,
    /// rather than waiting for the scene's graph to be compiled again.
    bool                                  optimization_applied { false };

    // ---- encoder counts
    /// Render and blit encoders the pass loop opened: this frame's while it is
    /// being encoded, and the last finished loop's. The composition and the
    /// poster are not scene passes and are not counted. Read by tests only;
    /// nothing in the draw path consults them.
    struct EncodeCounts
    {
        uint32_t render_passes { 0 };
        uint32_t scene_output_passes { 0 };
        uint32_t blit_passes { 0 };
        /// Render passes that load their target (colour, or a depth-only pass's depth image),
        /// and the bytes those loads read.
        uint32_t loaded_passes { 0 };
        uint64_t loaded_bytes { 0 };
        /// Render passes that open with the copy of a traded feedback image.
        uint32_t opening_copies { 0 };
        /// Render passes that store their depth attachment, and their multisampled colour.
        uint32_t stored_depth_attachments { 0 };
        uint32_t stored_multisample_attachments { 0 };
        /// Copies made by the GPU (blits and resampling passes) and the bytes they wrote, and
        /// copies replaced by a trade of textures, which write nothing.
        uint64_t copied_bytes { 0 };
        uint32_t traded_copies { 0 };
        /// Draws left out because they leave their target as it is, and clears and copies left
        /// out because nothing drawn reads what they leave.
        uint32_t noop_draws { 0 };
        uint32_t skipped_clears { 0 };
        uint32_t skipped_copies { 0 };
    };
    EncodeCounts frame_encodes;
    EncodeCounts last_frame_encodes;

    // ---- attachment lifetimes in a frame
    /// Per depth attachment, the last execution position of a pass that attaches it, and the
    /// depth images that are also named targets something may sample.
    std::unordered_map<const void*, std::size_t> depth_last_use;
    std::unordered_set<const void*>              sampled_depths;
    /// Per multisampled colour attachment, the last execution position of a pass that renders
    /// into it, and whether its samples can be read by the next frame: its first pass in the
    /// frame does anything but clear it.
    struct MultisampleUse
    {
        std::size_t last { 0 };
        bool        carried { true };
    };
    std::unordered_map<const void*, MultisampleUse> multisample_use;
    void planAttachmentStores();
    /// Whether a later pass, or the next frame, reads what the attachment holds after the
    /// render pass whose last pass is at execution `position`.
    bool depthNeededAfter(id<MTLTexture> depth, std::size_t position) const;
    bool multisampleNeededAfter(id<MTLTexture> attachment, std::size_t position) const;

    // ---- per-pass encode inputs
    /// Each description's colour target and, when it depth-tests, its depth
    /// attachment: resolved whenever the target table changes rather than
    /// looked up by name for every pass of every frame. nil where the table
    /// has none.
    std::vector<id<MTLTexture>> pass_targets;
    std::vector<id<MTLTexture>> pass_depths;
    /// Whether a pass samples the image it renders into. Such a pass starts a
    /// render pass of its own: an image cannot be sampled by the render pass
    /// it is attached to.
    std::vector<uint8_t>        pass_reads_own_target;
    id<MTLTexture>              scene_output_target { nil };
    std::string                 scene_output_key;

    // ---- feedback copies
    /// A copy that exists only so the next pass can read the image it is
    /// about to draw into: the graph copies the image `source_key` names into
    /// `copy_key`, and `reader` then draws into the source while sampling the
    /// copy. The copy's texture already holds the right pixels by the time the
    /// reader draws, if the two names trade textures instead: the copy's name
    /// takes the source's texture, which holds exactly what the copy would,
    /// and the reader draws into the other one after copying those pixels in
    /// as its render pass's first draw. That removes the copy and the load of
    /// the image back into tile memory, which at a scene's full size is most
    /// of what such a layer costs, and every name still reads what it did.
    ///
    /// Planned only where the trade is exact: both textures private to their
    /// one name, one size and format, one mip level, no depth attachment,
    /// neither image reused across frames, and the reader the next pass to
    /// touch the source, loading it rather than clearing to nothing or leaving
    /// it undefined. Nothing between the two writes the copy.
    struct FeedbackSwap
    {
        bool                     valid { false };
        std::size_t              reader { 0 };
        /// Whether the reader's render pass begins by copying the source in.
        /// A reader that clears needs none.
        bool                     prefix { false };
        std::string              source_key;
        std::string              copy_key;
        /// Passes that render into either name, whose cached target follows
        /// the trade.
        std::vector<std::size_t> source_passes;
        std::vector<std::size_t> copy_passes;
        /// A copy trade (`planCopyTrades`): later passes read the source before
        /// anything writes it, so the copy is left out and the names trade
        /// textures only after the last of them, at execution position
        /// `trade_after`. The source's texture is then stale until `reader`,
        /// its next writer, replaces it: in this frame (`reader_in_frame`),
        /// opening with the copy when it loads (`prefix`), or as the next
        /// frame's first pass on it. When that pass may leave the source as it
        /// is (`restores`: a hidden layer's draw, a load nothing proves it
        /// overwrites), the source is copied back from the copy's name before
        /// it while `stale`; nothing but the copy writes that name.
        bool                     deferred { false };
        bool                     reader_in_frame { true };
        bool                     restores { false };
        bool                     stale { false };
        std::size_t              trade_after { 0 };
    };
    /// One entry per description; meaningful only for copies.
    std::vector<FeedbackSwap>   feedback_swaps;
    bool snapshotBindingsAllowFetch(std::size_t copy_index, std::size_t reader) const;
    bool snapshotGeometryAllowsFetch(const Scene& scene, std::size_t copy_index, std::size_t reader) const;
    bool snapshotIsPrivateToReader(std::size_t copy_index, std::size_t reader, std::size_t slot) const;
    bool prepareFramebufferFetch(const Scene& scene, std::size_t copy, std::size_t reader);
    void tryAttachFramebufferFetch(const Scene& scene, std::size_t copy, std::size_t reader, bool eligible);
    bool activateFramebufferFetch(std::size_t copy_index, id<MTLTexture> target, const uint8_t* uniform_base);
    void markEmptyDynamicDrawNoop(std::size_t index, bool skip_empty_draws);
    /// Copy trades whose copy step has run in this frame and whose names trade
    /// once their `trade_after` position has been encoded.
    std::vector<std::size_t>    pending_copy_trades;
    /// The copy trades that may restore their source, by the execution
    /// position of the pass the restore comes before; and those stale when
    /// the frame began, stale again if it is abandoned.
    std::vector<std::pair<std::size_t, std::size_t>> copy_restores;
    std::vector<std::size_t>    stale_at_frame_start;
    /// The trades made while encoding this frame, undone if it is abandoned:
    /// its command buffer never runs, so the textures still hold what they
    /// held when the frame began.
    std::vector<std::size_t>    frame_swaps;
    /// Opening copies still owed in this frame: the texture a reader will
    /// render into, and the image it opens with. More than one can be owed at
    /// once -- the plan lets unrelated passes, other trades among them, run
    /// between a copy and its reader -- so each reader takes its own by target.
    std::vector<std::pair<id<MTLTexture>, id<MTLTexture>>> opening_copies;

    /// Traded copies of one source that share a small set of images instead
    /// of each keeping one. A copy takes an image from the set when it runs
    /// -- the source's own when it trades, a free one when it is blitted --
    /// and gives one back once its last reader has been encoded, so the set
    /// only has to cover the copies alive at the same time, not every copy.
    struct PooledCopy
    {
        std::size_t index { 0 };
        std::string key;
        __strong id<MTLTexture>* slot { nullptr };
    };
    struct PooledTrade
    {
        std::string                 source_key;
        __strong id<MTLTexture>*    source_slot { nullptr };
        std::vector<std::size_t>    source_passes;
        std::vector<PooledCopy>     copies;
        std::vector<id<MTLTexture>> images;
        std::vector<id<MTLTexture>> free;
    };
    std::vector<PooledTrade> pooled_trades;
    /// Per description: the group and copy a pooled copy step belongs to.
    std::vector<std::pair<int, int>> pooled_copy_at;
    /// Per description: the pooled copies whose image is free again from this
    /// pass on, because the pass before it was their last reader.
    std::vector<std::vector<std::pair<int, int>>> pooled_release_at;
    /// What every pooled name held when the frame began, put back if the
    /// frame is abandoned.
    std::vector<std::pair<__strong id<MTLTexture>*, id<MTLTexture>>> pooled_snapshot;
    /// Pooled copies run this frame; a frame that ran one is not a repeat.
    uint32_t pooled_moves { 0 };
    /// Pooled copies left out this frame because nothing drawn reads them (`hiddenCopyUnread`).
    std::vector<std::pair<int, int>> pooled_skipped;

    bool fail(std::string message)
    {
        last_error = std::move(message);
        present_gate.Invalidate();
        LOG_ERROR("metal render: %s", last_error.c_str());
        return false;
    }

    void releaseGraph();
    void drainQueue();
    void releasePresentation();
    void publishRenderTargetBytesGauge() noexcept;
    void refreshRenderTargetBytesGauge();
    void syncAuxRenderTargetBytes() noexcept;
    void refreshGeometryBufferBytesGauge();
    void publishEdrActiveGauge(bool active) noexcept;

    bool buildPresentation();
    id<MTLRenderPipelineState> presentPipelineFor(MTLPixelFormat format, PresentTransfer transfer = PresentTransfer::Identity);
    bool ensurePresentPipeline(MTLPixelFormat format, PresentTransfer transfer = PresentTransfer::Identity);
    /// `frame` is true for the composition a drawn frame presents: the one whose layout decides
    /// whether the blurred backdrop still has room to fill.
    bool encodeComposition(id<MTLCommandBuffer> command, id<MTLTexture> destination,
                           const Scene& scene, bool frame = false);
    /// The colour the composition clears to, which is what the bars around a fitted,
    /// original-size or scaled-down picture show: the scene's scheme colour, except under
    /// the blurred backdrop, which keeps black.
    std::array<float, 3> BorderColorFor(const Scene& scene) const {
        if (WallpaperScalingModeHasBlurredBackdrop(scaling_mode)) return { 0.0f, 0.0f, 0.0f };
        return scene.border_color;
    }
    /// Builds what the scaling mode needs for the blurred backdrop, or lets go of it when the
    /// mode is any other. Between frames only.
    void prepareBackdrop();
    void refreshDisplayOutput(Scene& scene);
    std::array<float,3> linearBorder(const std::array<float,3>& encoded);
    /// `output`, or the full-size picture MetalFX made of it when upscaling is on and the
    /// scene is drawn below full resolution. `frame` as for `encodeComposition`.
    id<MTLTexture> upscaledPicture(id<MTLCommandBuffer> command, id<MTLTexture> output,
                                   const Scene& scene, bool frame);
    /// `label` names its encoder (GPU labels on), nil leaves it unnamed.
    bool encodeScaledCopy(id<MTLCommandBuffer> command, id<MTLTexture> source,
                          id<MTLTexture> destination, NSString* label = nil);
    bool compile(Scene& scene, rg::RenderGraph& graph);
    /// Gives the compiled graph the render target sizes the scene holds now, keeping
    /// everything else of it: the prepared passes, their pipelines and vertex buffers, the
    /// uploaded images, the videos and the uniform storage. The targets, the copy plan,
    /// the reuse table and the texture trades are made again exactly as `compile` makes
    /// them, so the frame after it draws what a full compile would have drawn.
    bool resizeTargets(Scene& scene);
    void resolveTargetSizes(Scene& scene);
    bool usesDisplayFraming(const Scene& scene) const;
    void refreshRasterFraming(Scene& scene);
    /// Whether an SDR scene can be framed to a window of its cover raster under the setting,
    /// the current scaling mode and zoom, and the upscale (`raster_window`).
    bool sdrRasterWindowApplies(const Scene& scene) const;
    /// The window `resolveTargetSizes` sizes an SDR scene's targets from; empty when it
    /// stays unframed.
    render::SceneRasterWindow planRasterWindow(const Scene& scene, const Extent2D& fallback,
                                               const render::SceneRasterSurface& surface) const;
    /// How the unframed composition lays the cover raster on the output, per axis, mirrored
    /// for a flipped output. `zoom` stands in for the user's scaling factor.
    std::pair<render::RasterAxisPlacement, render::RasterAxisPlacement>
    coverPlacement(const Scene& scene, double zoom) const;
    void selectSampleCounts(Scene& scene);
    bool prepareTargets(Scene& scene);
    /// One scene target's image, labelled with its key; nil if Metal refuses it.
    id<MTLTexture> newSceneTarget(const std::string& name, const SceneRenderTarget& target);
    bool prepareDepthTargets();
    id<MTLDepthStencilState> depthStencilFor(bool test, bool write, MetalDepthCompare compare);
    void planCopyElision(Scene& scene);
    /// Fills the per-pass encode inputs from the current target tables.
    void refreshPassTargets(Scene& scene);
    /// Whether pass `index` draws this frame: a prepared draw whose layer is
    /// visible, or that has to produce its image for a consumer while hidden.
    /// The uniform write, the geometry upload and the encoder all ask this one
    /// question, so they cannot disagree about a pass.
    bool passDraws(std::size_t index) const;
    /// Whether the step's clear applies this frame. A step dropped for an input
    /// nothing produces drops its clear with it.
    bool passClears(std::size_t index) const;

    // ---- work nothing visible can see
    /// Per description, whether its draw leaves its target exactly as it is this frame
    /// (`markNoopDraws`): set once this frame's uniforms are written, after which `passDraws`
    /// answers false for it, and cleared again before the next frame writes them.
    std::vector<uint8_t>     noop_draws;
    /// The passes whose draw `prepareNoopProof` made a candidate, in pass order.
    std::vector<std::size_t> noop_candidates;
    /// Proves, when the pass is prepared, what this frame's uniforms then decide: the shader's
    /// colour is a product of uniforms and constants on every channel, and its blend keeps the
    /// destination wherever alpha is 0.
    void prepareNoopProof(const ScenePassDescription& desc, PreparedPass& out) const;
    /// Whether pass `index`'s draw, with this frame's uniforms at `uniform_base`, writes alpha 0
    /// over finite colour into an image whose texels its blend gives back unchanged.
    bool passLeavesTargetAsIs(std::size_t index, const uint8_t* uniform_base) const;
    void markNoopDraws(const uint8_t* uniform_base);

    /// A clear that only a hidden layer's passes would see this frame: the clear of an effect
    /// buffer, or a hidden draw's first-use clear, of a name no other name shares a trade,
    /// alias, pin or attachment with. `readers` are the passes after it, up to the next pass
    /// that clears the name again, that sample it or draw into it without clearing; the
    /// next frame's passes before it read none of it, whatever they draw then. While none of
    /// `readers` draws, the clear changes nothing any drawn pass or the next frame sees.
    struct HiddenClear
    {
        std::vector<std::size_t> readers;
    };
    /// Per description, its entry in `hidden_clears`, or -1.
    std::vector<int32_t>     hidden_clear_at;
    std::vector<HiddenClear> hidden_clears;
    /// Likewise for a copy all of whose readers are draws after it, of a name only it writes:
    /// while none of them draws, nothing reads what it would leave before the next frame's copy
    /// replaces it. Names a rebuild carries over (composites, layer links) are left alone.
    std::vector<int32_t>     hidden_copy_at;
    std::vector<HiddenClear> hidden_copies;
    /// Builds `hidden_clear_at` and `hidden_copy_at` for the current plan; called whenever the
    /// pass targets are.
    void planHiddenWork(const Scene& scene);
    /// Whether no reader of hidden clear, or copy, `index` draws this frame.
    bool hiddenClearUnread(std::size_t index) const;
    bool hiddenCopyUnread(std::size_t index) const;
    /// Images a left-out clear left as they were, with the colour the clear would have left in
    /// them: what they hold is read by nothing before a pass clears them again, but an image
    /// carried into another plan or graph is given that colour first (`settleHiddenClears`).
    /// An image a frame writes is no longer one of them.
    std::vector<std::pair<id<MTLTexture>, MTLClearColor>> hidden_stale;
    std::vector<std::pair<id<MTLTexture>, MTLClearColor>> hidden_stale_at_frame_start;
    void forgetHiddenStale(id<MTLTexture> written)
    {
        if (hidden_stale.empty()) return;
        std::erase_if(hidden_stale, [written](const auto& entry) { return entry.first == written; });
    }
    /// Clears every image a left-out clear left as it was to that clear's colour, into `command`.
    void settleHiddenClears(id<MTLCommandBuffer> command);
    /// Decides which copies are replaced by a trade of textures. Called after
    /// the reuse table is built, because a reused image must keep its texture.
    void planFeedbackSwaps(const Scene& scene);
    /// Lets targets whose lifetimes in the frame do not overlap share one
    /// image. Called after the reuse table is built, because a pinned target
    /// must keep its own.
    void shareTargetImages(Scene& scene);
    /// Turns the traded copies of a source into a pooled trade where every
    /// one of them qualifies. Called after the trades are planned.
    void planPooledTrades(Scene& scene);
    /// Replaces copies the feedback trades leave alone with a trade made after
    /// the source's last reader (`FeedbackSwap::deferred`). Called after the
    /// pooled trades are planned, whose names it leaves alone.
    void planCopyTrades(Scene& scene);
    /// Whether copy trade `index`'s next writer of the source replaces it this
    /// frame; otherwise the copy is made as a copy.
    bool copyTradeWriterRenders(std::size_t index) const;
    /// Whether the next frame's first pass on copy trade `index`'s source writes
    /// all of it in this frame without reading it, so a stale source needs no
    /// restore.
    bool copyTradeWriterReplaces(std::size_t index, const uint8_t* uniform_base);
    /// Copies every stale source back from its copy's name into `command`, before
    /// the plan that knows it is stale is dropped.
    void settleCopyTrades(id<MTLCommandBuffer> command);
    /// Gives every pooled copy an image of its own again, before a change of
    /// plan, so nothing is left sharing outside a pooled trade.
    void releasePooledTrades();
    /// The frame-start state of the pooled trades: free sets and snapshot.
    void beginPooledTrades();
    /// Puts every pooled name back to what it held when the frame began.
    void abandonPooledTrades(Scene& scene);
    bool ensureSceneCopyPipeline(MTLPixelFormat format);
    /// Whether the reader of copy `index` renders this frame. A reader that
    /// neither draws nor clears opens no render pass, so it could not copy
    /// the source in, and the copy is executed as a copy instead.
    bool feedbackReaderRenders(std::size_t index) const;
    /// Trades the textures of copy `index`'s two names, everywhere this backend
    /// looks them up. Its own inverse.
    void tradeFeedbackTextures(std::size_t index);
    void collapsePrivateEffectChains(const Scene& scene, std::vector<render::StaticPassDesc>& descs) const;
    void configureSceneOpeningReuse(std::vector<render::StaticPassDesc>& descs);
    void foldSceneOpeningSamples(const uint8_t* uniform_base);
    void compileStaticCache(Scene& scene);
    void releaseSceneOptimization();
    /// Rebuilds the copy plan, the target table and the reuse table for the
    /// current setting, at a frame boundary. Clears for targets that regain an
    /// image of their own are encoded into `command`, so nothing waits.
    bool applySceneOptimizationSetting(Scene& scene, id<MTLCommandBuffer> command);
    render::StaticPassSample frameSample(Scene& scene, std::size_t index) const;
    /// Fills `static_skip` for this frame. False means nothing may be skipped.
    bool planStaticSkips(Scene& scene, const uint8_t* uniform_base);
    bool clearTargetsOnce(const Scene& scene);
    void holdTargetsForRebuild();
    /// Targets held across a graph rebuild of the same scene, keyed by target name.
    std::unordered_map<std::string, id<MTLTexture>> held_targets;
    std::unordered_map<std::string, id<MTLTexture>> held_ms_targets;
    /// Textures reused from `held_targets` that already hold the previous frame's pixels.
    std::unordered_set<const void*> preserved_targets;
    /// Targets a resize made, to be cleared by the next frame's own command buffer
    /// ahead of every pass in it: nothing waits on the GPU for a resize.
    std::vector<std::pair<id<MTLTexture>, MTLClearColor>> pending_target_clears;
    /// Set while `resizeTargets` allocates, so `prepareTargets` leaves the clear to the frame.
    bool defer_target_clears { false };
    bool prepareDraw(Scene& scene, std::size_t index, PreparedPass& out);
    /// Collects finished optional builds and starts the ones now wanted.
    ///
    /// Runs at a frame boundary and never blocks: everything expensive happens
    /// on the variant queue, and a pass whose variant is not ready draws with
    /// the ordinary program exactly as it did before the variant existed.
    bool pumpVideoPlaneVariants(Scene& scene, bool planes_enabled);
    /// Turns a compiled variant and its pipeline into a draw this pass can
    /// switch to. Never fails the pass: a variant that cannot be used is
    /// refused and the ordinary program keeps the material.
    bool installVideoPlaneDraw(Scene& scene, std::size_t index, PreparedPass& out,
                               const SceneMetalVideoPlaneVariant& variant,
                               std::map<uint32_t, id<MTLRenderPipelineState>> pipelines);
    /// Publishes what each video texture's consumers can use, before the next
    /// frame is imported.
    void updateVideoDemand(bool planes_enabled);
    /// Decides, per pass, whether this frame is drawn with the plane variant.
    void selectVideoPlaneDraws(bool planes_enabled);
    /// The path this frame took, refined with whether an optional program is
    /// still on its way.
    ///
    /// "Preparing" is said only while something is genuinely in flight -- a
    /// translation queued or running, or a pipeline being built. A material for
    /// which the variant was refused, or which never had a candidate, reports
    /// the plain converting path, because nothing further is coming.
    [[nodiscard]] VideoFramePath framePathReport(bool planes_enabled) const
    {
        const auto path = video.path();
        if (path != VideoFramePath::Nv12Converted || ! planes_enabled) return path;
        for (const auto& pass : prepared) {
            if (pass.program == nullptr || ! pass.program->hasVideoPlaneCandidate()) continue;
            if (pass.variant_build == VariantBuild::Building) {
                return VideoFramePath::Nv12ConvertedPreparing;
            }
            if (pass.variant_build != VariantBuild::Idle) continue;
            const auto state = pass.program->videoPlaneState();
            if (state == SceneMetalVariantState::Pending ||
                state == SceneMetalVariantState::Ready) {
                return VideoFramePath::Nv12ConvertedPreparing;
            }
        }
        return path;
    }

    /// Copies this frame's simulated geometry into the slot the frame owns.
    /// False means the mesh no longer matches what the pipeline was built for,
    /// which fails the frame rather than drawing it against a stale layout.
    bool uploadDynamicMesh(PreparedPass& pass, const ScenePassDescription& desc,
                           std::string* error);
    /// `image_slot` selects one slot of a multi-image sprite sheet; negative
    /// means the first, which is what every non-sprite texture has.
    void prepareLightCookies(Scene& scene);
    void refreshLightCookie(Scene& scene);
    id<MTLTexture> resolveTexture(Scene& scene, const std::string& key,
                                  id<MTLSamplerState>* sampler_out, int image_slot = -1);
    /// Names the replaceable images this graph binds. Called once per compiled
    /// graph, because the answer cannot change inside one.
    void collectRuntimeImageKeys(Scene& scene);
    /// Brings this frame's slot of every replaceable image up to date, before
    /// anything samples one. Uploads nothing when the content has not changed,
    /// which is the ordinary case for a text layer standing still.
    void refreshRuntimeImages(Scene& scene);
    id<MTLSamplerState> samplerFor(const TextureSample& sample);
    /// A 1x1 texture of the declared type that reads zero, made once per type.
    id<MTLTexture> standInTexture(MetalDescriptorBinding::Image image);
    std::array<id<MTLTexture>, 5> stand_in_textures {};
    /// Whether slot `slot` of `desc` samples a published cover this frame instead of the
    /// layer composite it names; see `SceneMaterial::cover_slots`.
    bool coverShown(const ScenePassDescription& desc, std::size_t slot) const;
    /// The same wrap modes with linear filtering, for the chroma plane.
    id<MTLSamplerState> chromaSamplerFor(const TextureSample& sample);
    id<MTLRenderPipelineState> pipelineFor(const MetalPipelineKey& key,
                                           const std::vector<SceneMetalStage>& stages,
                                           MTLVertexDescriptor* vertex_descriptor);
    void computeDemandReasons(Scene& scene, rg::RenderGraph& graph);
    void writeUniforms(Scene& scene, const ScenePassDescription& desc, PreparedPass& pass,
                       const MetalShaderReflection& reflection, bool planes_active,
                       uint8_t* destination);
    WallpaperScalingLayout scalingLayout(const Scene& scene, uint32_t width,
                                         uint32_t height) const;
};

void MetalRender::Impl::releaseSceneOptimization()
{
    if (static_pinned_bytes != 0) {
        render::AdjustSceneOptimizationPinnedBytes(-static_cast<int64_t>(static_pinned_bytes));
        static_pinned_bytes = 0;
    }
    static_cache.Reset();
    scene_opening.reset();
    static_samples.clear();
    static_skip.clear();
    audio_sampled.clear();
    parallax_sampled.clear();
    copy_elision.clear();
    target_aliases.clear();
    elided_copies         = 0;
    optimization_compiled = false;
}

void MetalRender::Impl::releaseGraph()
{
    framing_scene = nullptr;
    sorted_draws.clear();
    sorted_scratch.clear();
    sorted_owner_passes.clear();
    reflected_owner_passes.clear();
    sorted_owner_rank.clear();
    sorting_sample_targets.clear();
    sorting_slots.clear();
    reflected_sorting_slots.clear();
    sorting_history_slots.clear();
    sorting_history.clear();
    execution_order.clear();
    execution_rank.clear();
    sorting_direction_valid = false;

    video.release();
    poster.invalidate();
    releaseSceneOptimization();
    frame_drawn = false;
    present_gate.Invalidate();
    descriptions.clear();
    prepared.clear();
    shared_geometry.clear();
    pending_target_clears.clear();
    preserved_targets.clear();
    targets.clear();
    ms_targets.clear();
    target_samples.clear();
    // The full-size picture of the output just let go; a graph compiled next makes its own.
    upscaler.release();
    owned_targets.clear();
    depth_targets.clear();
    ms_depth_targets.clear();
    pass_targets.clear();
    pass_depths.clear();
    pass_reads_own_target.clear();
    scene_output_target = nil;
    scene_output_key.clear();
    feedback_swaps.clear();
    frame_swaps.clear();
    opening_copies.clear();
    pending_copy_trades.clear();
    copy_restores.clear();
    stale_at_frame_start.clear();
    pooled_trades.clear();
    pooled_copy_at.clear();
    pooled_release_at.clear();
    pooled_snapshot.clear();
    noop_draws.clear();
    noop_candidates.clear();
    hidden_clear_at.clear();
    hidden_clears.clear();
    hidden_copy_at.clear();
    hidden_copies.clear();
    hidden_stale.clear();
    hidden_stale_at_frame_start.clear();
    images.clear();
    cookie_sources_ready = cookie_binding_ready = cookie_projection_read = false;
    bound_cookie_light = nullptr;
    light_cookie_texture = nil;
    light_cookie_sampler = nil;
    runtime_image_rings.clear();
    runtime_image_keys.clear();
    runtime_image_uploads = 0;
    samplers.clear();
    // A new graph, and nothing an optional build started for the old one may
    // arrive in it. The mailbox is replaced rather than emptied, so a build
    // still running writes into a box nobody reads and the pipeline it produces
    // is simply dropped -- the shared program cache keeps it, so a scene that
    // comes back does not pay for it again.
    ++graph_generation;
    variant_mailbox = std::make_shared<VariantPipelineMailbox>();
    reported_path.store(VideoFramePath::None);
    uniform_rings.clear();
    uniform_ring_size = 0;
    graph_ready       = false;
    demand_reasons    = static_cast<uint32_t>(render::DynamicReason::UnknownInput);
    has_parallax_pass = false;
    core_target_bytes = 0;
    aux_target_bytes  = backdrop.allocatedBytes() + upscaler.allocatedBytes();
    publishRenderTargetBytesGauge();
    geometry_buffer_bytes_gauge.store(0, std::memory_order_relaxed);
    if (counters != nullptr) counters->SetGauge(OWE_RC_GEOMETRY_BUFFER_BYTES, 0);
}

void MetalRender::Impl::publishRenderTargetBytesGauge() noexcept
{
    const uint64_t total = core_target_bytes + aux_target_bytes;
    render_target_bytes_gauge.store(total, std::memory_order_relaxed);
    if (counters != nullptr) counters->SetGauge(OWE_RC_RENDER_TARGET_BYTES, total);
}

void MetalRender::Impl::refreshRenderTargetBytesGauge()
{
    std::unordered_set<const void*> counted;
    uint64_t                        bytes = 0;
    for (const auto* table : { &targets, &depth_targets, &ms_targets, &ms_depth_targets }) {
        for (const auto& [key, texture] : *table) {
            (void)key;
            if (texture == nil || ! counted.insert((__bridge const void*)texture).second) continue;
            bytes += texture.allocatedSize;
        }
    }
    core_target_bytes = bytes;
    aux_target_bytes  = backdrop.allocatedBytes() + upscaler.allocatedBytes();
    publishRenderTargetBytesGauge();
}

void MetalRender::Impl::syncAuxRenderTargetBytes() noexcept
{
    const uint64_t aux = backdrop.allocatedBytes() + upscaler.allocatedBytes();
    if (aux != aux_target_bytes) {
        aux_target_bytes = aux;
        publishRenderTargetBytesGauge();
    }
}

void MetalRender::Impl::refreshGeometryBufferBytesGauge()
{
    std::unordered_set<const void*> seen;
    uint64_t                        bytes = 0;
    const auto add = [&](id<MTLBuffer> buffer) {
        if (buffer != nil && seen.insert((__bridge const void*)buffer).second) {
            bytes += buffer.length;
        }
    };
    for (const auto& pass : prepared) {
        for (const auto buffer : pass.vertex_buffers) add(buffer);
        add(pass.index_buffer);
        for (const auto& ring : pass.dynamic_vertex_rings) {
            for (const auto buffer : ring) add(buffer);
        }
        for (const auto buffer : pass.dynamic_index_ring) add(buffer);
    }
    geometry_buffer_bytes_gauge.store(bytes, std::memory_order_relaxed);
    if (counters != nullptr) counters->SetGauge(OWE_RC_GEOMETRY_BUFFER_BYTES, bytes);
}

void MetalRender::Impl::publishEdrActiveGauge(bool active) noexcept
{
    if (edr_active_gauge) edr_active_gauge->store(active, std::memory_order_relaxed);
    if (counters != nullptr) counters->SetGauge(OWE_RC_EDR_ACTIVE, active ? 1u : 0u);
}

void MetalRender::Impl::drainQueue()
{
    if (queue == nil) return;
    // A stopped render loop can still have scheduled presents in Metal's completion thread.
    // Keep the layer alive until those callbacks (including Metal HUD tracking) have run.
    id<MTLCommandBuffer> drain = [queue commandBuffer];
    [drain commit];
    [drain waitUntilCompleted];
}

void MetalRender::Impl::releasePresentation()
{
    // The pipelines survive: they depend on the device and a colour format, not
    // on the layer, and a scaled copy still needs its own one after a display
    // reconfiguration has released the surface.
    display_output.reset();
    poster.invalidate();
    frame_drawn              = false;
    present_gate.Invalidate();
    present_library          = nil;
    present_vertices         = nil;
    present_vertices_flipped = nil;
    present_sampler          = nil;
    layer                    = nil;
    publishEdrActiveGauge(false);
}

void MetalRender::Impl::prepareBackdrop()
{
    if (! WallpaperScalingModeHasBlurredBackdrop(scaling_mode)) {
        backdrop.release();
        syncAuxRenderTargetBytes();
        return;
    }
    // Before the renderer has a device the pipelines wait for `buildPresentation`.
    if (device == nil || present_library == nil) return;
    if (! backdrop.buildPipelines(device, drawable_format, composition_linear)) {
        LOG_ERROR("metal render: the blurred backdrop is off: %s", backdrop.error().c_str());
    }
    syncAuxRenderTargetBytes();
}

std::array<float,3> MetalRender::Impl::linearBorder(const std::array<float,3>& encoded) {
    if (!linear_border_valid || encoded != linear_border_source) {
        linear_border_source = encoded;
        for (std::size_t i = 0; i < encoded.size(); ++i) {
            const float v = std::max(0.0f, encoded[i]);
            linear_border_value[i] = v <= 0.04045f ? v / 12.92f
                : std::pow((v + 0.055f) / 1.055f, 2.4f);
        }
        linear_border_valid = true;
    }
    return linear_border_value;
}

void MetalRender::Impl::refreshDisplayOutput(Scene& scene) {
    composition_linear = scene.output_linear;
    if (scene.output_linear) {
        if (!display_output && layer != nil)
            display_output = std::make_unique<MetalDisplayOutput>(
                layer, display_characteristics, display_changed, display_id, edr_active_gauge);
        if (display_output) {
            display_output->Request(scene.display_hdr && display_hdr_output_allowed);
            const float headroom = display_output->Headroom();
            if (headroom != scene.display_hdr_headroom) {
                scene.display_hdr_headroom = headroom;
                if (const auto material = scene.display_hdr_combine_material.lock()) {
                    const float values[]{1.0f, headroom - 1.0f, 0.0f, 0.0f};
                    material->customShader.constValues["g_RenderVar0"] = ShaderValue(values,4);
                }
                // The existing per-material signature invalidates the combine
                // and its consumers; unchanged source passes remain reusable.
            }
        }
    } else {
        display_output.reset();
    }
    publishEdrActiveGauge(display_output && display_output->Extended());
    if (layer != nil && layer.pixelFormat != MTLPixelFormatInvalid) drawable_format = layer.pixelFormat;
    if (present_library != nil)
        (void)ensurePresentPipeline(drawable_format, TransferFor(drawable_format, scene.output_linear));
    prepareBackdrop();
    present_gate.Invalidate();
}

bool MetalRender::Impl::buildPresentation()
{
    present_gate.Invalidate();
    NSError* error = nil;
    NSString* source =
        [[NSString alloc] initWithBytes:kPresentShaderSource.data()
                                 length:kPresentShaderSource.size()
                               encoding:NSUTF8StringEncoding];
    MTLCompileOptions* options = [MTLCompileOptions new];
    id<MTLLibrary> library = [device newLibraryWithSource:source options:options error:&error];
    if (library == nil) {
        return fail(std::string("presentation shader failed to compile: ") +
                    (error != nil ? error.localizedDescription.UTF8String : "unknown error"));
    }
    present_library = library;
    if (! ensurePresentPipeline(drawable_format)) return false;

    present_vertices = [device newBufferWithBytes:kPresentVertices
                                           length:sizeof(kPresentVertices)
                                          options:MTLResourceStorageModeShared];
    present_vertices_flipped = [device newBufferWithBytes:kPresentVerticesFlipped
                                                   length:sizeof(kPresentVerticesFlipped)
                                                  options:MTLResourceStorageModeShared];
    if (present_vertices == nil || present_vertices_flipped == nil) {
        return fail("presentation vertices could not be allocated");
    }

    MTLSamplerDescriptor* sampler_descriptor = [MTLSamplerDescriptor new];
    sampler_descriptor.minFilter    = MTLSamplerMinMagFilterLinear;
    sampler_descriptor.magFilter    = MTLSamplerMinMagFilterLinear;
    sampler_descriptor.sAddressMode = MTLSamplerAddressModeClampToEdge;
    sampler_descriptor.tAddressMode = MTLSamplerAddressModeClampToEdge;
    present_sampler = [device newSamplerStateWithDescriptor:sampler_descriptor];
    if (present_sampler == nil) return fail("presentation sampler could not be created");
    prepareBackdrop();
    return true;
}

id<MTLRenderPipelineState> MetalRender::Impl::presentPipelineFor(MTLPixelFormat format, PresentTransfer transfer)
{
    const auto found = present_pipelines.find(PresentKey(format, transfer));
    return found != present_pipelines.end() ? found->second : nil;
}

bool MetalRender::Impl::ensurePresentPipeline(MTLPixelFormat format, PresentTransfer transfer)
{
    if (presentPipelineFor(format, transfer) != nil) return true;
    if (present_library == nil) return fail("the presentation shader is not available");

    MTLRenderPipelineDescriptor* descriptor = [MTLRenderPipelineDescriptor new];
    descriptor.vertexFunction   = [present_library newFunctionWithName:@"owe_present_vertex"];
    NSString* fragment = transfer == PresentTransfer::EncodeSRGB ? @"owe_present_encode"
        : transfer == PresentTransfer::DecodeSRGB ? @"owe_present_decode" : @"owe_present_fragment";
    descriptor.fragmentFunction = [present_library newFunctionWithName:fragment];
    descriptor.colorAttachments[0].pixelFormat = format;

    NSError* error = nil;
    id<MTLRenderPipelineState> pipeline =
        [device newRenderPipelineStateWithDescriptor:descriptor error:&error];
    if (pipeline == nil) {
        return fail(std::string("presentation pipeline failed to build: ") +
                    (error != nil ? error.localizedDescription.UTF8String : "unknown error"));
    }
    present_pipelines.emplace(PresentKey(format, transfer), pipeline);
    return true;
}

/// Copies `source` onto the whole of `destination` through a render pass.
///
/// A blit cannot do this: Metal's texture-to-texture blit requires matching
/// sizes and compatible formats, and the scene's own post-process chain copies
/// between buffers that differ in both -- a full-resolution buffer into a half
/// one, for instance. Skipping such a copy, which is what this used to do,
/// left the destination holding the previous frame while every later pass read
/// it as if it were fresh.
bool MetalRender::Impl::encodeScaledCopy(id<MTLCommandBuffer> command, id<MTLTexture> source,
                                         id<MTLTexture> destination, NSString* label)
{
    if (command == nil || source == nil || destination == nil) return false;
    id<MTLRenderPipelineState> pipeline = presentPipelineFor(destination.pixelFormat);
    if (pipeline == nil) return false;

    MTLRenderPassDescriptor* descriptor = [MTLRenderPassDescriptor renderPassDescriptor];
    descriptor.colorAttachments[0].texture     = destination;
    // The draw covers every texel, so there is nothing to preserve or clear.
    descriptor.colorAttachments[0].loadAction  = MTLLoadActionDontCare;
    descriptor.colorAttachments[0].storeAction = MTLStoreActionStore;

    id<MTLRenderCommandEncoder> encoder = [command renderCommandEncoderWithDescriptor:descriptor];
    if (encoder == nil) return false;
    if (label != nil) encoder.label = label;
    [encoder setViewport:(MTLViewport) { 0.0, 0.0, (double)destination.width,
                                         (double)destination.height, 0.0, 1.0 }];
    [encoder setScissorRect:(MTLScissorRect) { 0, 0, destination.width, destination.height }];
    [encoder setCullMode:static_cast<MTLCullMode>(kSceneCullMode)];
    [encoder setRenderPipelineState:pipeline];
    // Never the flipped vertices: a copy inside the frame is not presentation,
    // and the user's horizontal flip applies once, at the end.
    [encoder setVertexBuffer:present_vertices offset:0 atIndex:0];
    [encoder setFragmentTexture:source atIndex:0];
    [encoder setFragmentSamplerState:present_sampler atIndex:0];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
    [encoder endEncoding];
    return true;
}

/// Draws the scene's output image into `destination` with the user's scaling
/// mode, zoom and horizontal flip.
///
/// One implementation for the drawable and for a poster capture. Two would drift
/// and the drift would show as a poster that is framed differently from the
/// wallpaper it claims to be a picture of. The layout is computed from the
/// destination's own size, which is the only thing that differs between them.
bool MetalRender::Impl::encodeComposition(id<MTLCommandBuffer> command,
                                          id<MTLTexture> destination, const Scene& scene,
                                          bool frame)
{
    if (command == nil || destination == nil) return false;
    const auto output = targets.find(scene.ResolveRenderTargetName(SpecTex_Default));
    if (output == targets.end()) return false;
    const auto transfer = TransferFor(destination.pixelFormat, scene.output_linear);
    id<MTLRenderPipelineState> pipeline = presentPipelineFor(destination.pixelFormat, transfer);
    if (pipeline == nil) {
        if (!ensurePresentPipeline(destination.pixelFormat, transfer)) return false;
        pipeline = presentPipelineFor(destination.pixelFormat, transfer);
    }

    auto layout =
        scalingLayout(scene, (uint32_t)destination.width, (uint32_t)destination.height);
    // Where the picture goes, in destination pixels: the layout's viewport, unless the scene
    // draws a window of its cover raster.
    double picture_x = layout.viewport_px.x, picture_y = layout.viewport_px.y;
    double picture_w = layout.viewport_px.width, picture_h = layout.viewport_px.height;
    if (scene.display_framed && raster_window.Framed()) {
        // The window goes where its texels sit in the cover raster the layout's viewport
        // holds, so every destination pixel samples the very position the whole raster
        // would give it. The bars and scissor are the unframed composition's.
        const auto& window = raster_window;
        std::tie(picture_x, picture_w) = render::RasterWindowFootprint(
            window.cover.width, window.x, window.size.width, layout.viewport_px.x,
            layout.viewport_px.width, horizontal_flip);
        std::tie(picture_y, picture_h) = render::RasterWindowFootprint(
            window.cover.height, window.y, window.size.height, layout.viewport_px.y,
            layout.viewport_px.height, false);
    } else if (scene.display_framed) {
        // The image has already been placed before bloom. Preserve the old
        // scheme-colour bands, and flip the full output only after the
        // pre-raster layout has reflected its placement when requested.
        const int32_t width = static_cast<int32_t>(destination.width);
        const int32_t height = static_cast<int32_t>(destination.height);
        const int32_t left = std::clamp(layout.viewport_px.x, 0, width);
        const int32_t top = std::clamp(layout.viewport_px.y, 0, height);
        const int32_t right = std::clamp(layout.viewport_px.x + layout.viewport_px.width, 0, width);
        const int32_t bottom = std::clamp(layout.viewport_px.y + layout.viewport_px.height, 0, height);
        layout.viewport_px = {0, 0, width, height};
        layout.scissor_px = {left, top, std::max(0, right-left), std::max(0, bottom-top)};
        layout.backdrop = false;
        picture_x = 0.0, picture_y = 0.0, picture_w = width, picture_h = height;
    }

    // Before the pass below opens: MetalFX encodes its own work into the command buffer.
    id<MTLTexture> picture = upscaledPicture(command, output->second, scene, frame);

    // The copy for the bars is made first, so the composition below can read it. It exists
    // while a composition has room to fill: the first frame that has none lets it go.
    bool draw_backdrop = false;
    if (WallpaperScalingModeHasBlurredBackdrop(scaling_mode)) {
        if (layout.backdrop) {
            draw_backdrop = backdrop.buildPipelines(device, destination.pixelFormat, scene.output_linear) &&
                            backdrop.encodeMaking(command, output->second);
        } else if (frame) {
            backdrop.releaseImages();
        }
    }
    syncAuxRenderTargetBytes();

    MTLRenderPassDescriptor* present = [MTLRenderPassDescriptor renderPassDescriptor];
    present.colorAttachments[0].texture     = destination;
    // Cleared, so the bars around a fitted picture are the wallpaper's scheme colour
    // (black without one, WE sub_14017FA70) rather than whatever the destination held.
    // The blurred backdrop fills its bars itself and keeps black under it.
    const auto bars = BorderColorFor(scene);
    present.colorAttachments[0].loadAction  = MTLLoadActionClear;
    present.colorAttachments[0].storeAction = MTLStoreActionStore;
    const auto clear_color = TransferFor(destination.pixelFormat, false) == PresentTransfer::DecodeSRGB
        ? linearBorder(bars) : bars;
    present.colorAttachments[0].clearColor = MTLClearColorMake(
        clear_color[0], clear_color[1], clear_color[2], 1.0);

    id<MTLRenderCommandEncoder> encoder = [command renderCommandEncoderWithDescriptor:present];
    if (encoder == nil) return false;
    if (GpuLabelsEnabled() && ! draw_backdrop) {
        encoder.label = GpuLabel(std::string(frame ? "composition " : "offscreen composition ") +
                                 std::to_string(picture.width) + "x" + std::to_string(picture.height) +
                                 " -> " + std::to_string(destination.width) + "x" +
                                 std::to_string(destination.height) + " " +
                                 PixelFormatLabel(destination.pixelFormat));
    }
    if (draw_backdrop) {
        encoder.label = @"Wallpaper composition with blurred backdrop";
        // Only the room around the picture: its own pixels are the ones Fit draws.
        const PixelRect display { 0, 0, (int32_t)std::min<NSUInteger>(std::max(0, layout.scissor_px.width), destination.width),
                                  (int32_t)std::min<NSUInteger>(std::max(0, layout.scissor_px.height), destination.height) };
        const FlippedViewportBox copy_box {
            .x      = (double)layout.backdrop_px.x,
            .y      = (double)(layout.backdrop_px.y + std::max(1, layout.backdrop_px.height)),
            .width  = (double)std::max(1, layout.backdrop_px.width),
            .height = -(double)std::max(1, layout.backdrop_px.height),
        };
        const auto copy_viewport = ToMetalViewport(copy_box);
        backdrop.encodeBands(encoder, ComputeSurroundBands(display, layout.viewport_px),
                             (MTLViewport) { copy_viewport.origin_x, copy_viewport.origin_y,
                                             copy_viewport.width, copy_viewport.height, 0.0, 1.0 },
                             horizontal_flip);
    }
    const FlippedViewportBox viewport {
        .x      = picture_x,
        .y      = picture_y + std::max(1.0, picture_h),
        .width  = std::max(1.0, picture_w),
        .height = -std::max(1.0, picture_h),
    };
    const auto metal_viewport = ToMetalViewport(viewport);
    [encoder setViewport:(MTLViewport) { metal_viewport.origin_x, metal_viewport.origin_y,
                                         metal_viewport.width, metal_viewport.height, 0.0, 1.0 }];
    const NSUInteger scissor_width  = (NSUInteger)std::max(0, layout.scissor_px.width);
    const NSUInteger scissor_height = (NSUInteger)std::max(0, layout.scissor_px.height);
    [encoder setScissorRect:(MTLScissorRect) { (NSUInteger)std::max(0, layout.scissor_px.x),
                                               (NSUInteger)std::max(0, layout.scissor_px.y),
                                               std::min(scissor_width, destination.width),
                                               std::min(scissor_height, destination.height) }];
    [encoder setCullMode:static_cast<MTLCullMode>(kSceneCullMode)];
    [encoder setRenderPipelineState:pipeline];
    [encoder setVertexBuffer:(horizontal_flip ? present_vertices_flipped : present_vertices)
                      offset:0
                     atIndex:0];
    [encoder setFragmentTexture:picture atIndex:0];
    [encoder setFragmentSamplerState:present_sampler atIndex:0];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
    [encoder endEncoding];
    return true;
}

id<MTLTexture> MetalRender::Impl::upscaledPicture(id<MTLCommandBuffer> command,
                                                  id<MTLTexture> output, const Scene& scene,
                                                  bool frame)
{
    const double scale = render::ResolveSceneRenderScale(scene);
    if (MetalUpscalingEnabled() && scale < 1.0) {
        // The size the scene's output has at full resolution, so the composition samples
        // the picture exactly as it would at render scale 1.
        constexpr int32_t kMaxDimension = 16384;
        const auto width  = (uint32_t)std::min(
            kMaxDimension, render::ResolveScreenBoundRenderTargetDimension((double)output.width, 1.0 / scale));
        const auto height = (uint32_t)std::min(
            kMaxDimension, render::ResolveScreenBoundRenderTargetDimension((double)output.height, 1.0 / scale));
        if (width > output.width || height > output.height) {
            id<MTLTexture> upscaled = upscaler.encode(device, command, output, width, height);
            if (upscaled != nil) return upscaled;
            // A refusal is kept, not released, so the next frame does not try again.
            return output;
        }
        // Nothing to bring back at this size: the image made for a larger one goes.
        if (frame) upscaler.release();
    } else if (frame) {
        // Like the backdrop's images: the first drawn frame that has no use for it lets it go.
        upscaler.release();
    }
    return output;
}

id<MTLSamplerState> MetalRender::Impl::samplerFor(const TextureSample& sample)
{
    const char key_bytes[7] = {
        static_cast<char>(sample.wrapS),
        static_cast<char>(sample.wrapT),
        static_cast<char>(sample.magFilter),
        static_cast<char>(sample.minFilter),
        static_cast<char>(sample.mipFilter),
        static_cast<char>(sample.maxAnisotropy),
        static_cast<char>(sample.compare),
    };
    const std::string key(key_bytes, sizeof(key_bytes));
    if (auto found = samplers.find(key); found != samplers.end()) return found->second;

    MTLSamplerDescriptor* descriptor = [MTLSamplerDescriptor new];
    descriptor.sAddressMode = ToMetalAddressMode(sample.wrapS);
    descriptor.tAddressMode = ToMetalAddressMode(sample.wrapT);
    // A volume (the colour-grading LUTs) wraps in depth as it does across.
    descriptor.rAddressMode = ToMetalAddressMode(sample.wrapS);
    // D3D BORDER with colour 0,0,0,0.
    descriptor.borderColor   = MTLSamplerBorderColorTransparentBlack;
    descriptor.maxAnisotropy = std::max<NSUInteger>(1, sample.maxAnisotropy);
    if (sample.compare == TextureSample::Compare::Greater) {
        descriptor.compareFunction = MTLCompareFunctionGreater;
    }
    descriptor.magFilter    = ToMetalFilter(sample.magFilter);
    descriptor.minFilter    = ToMetalFilter(sample.minFilter);
    // Only a texture whose file asks for point sampling picks its mip level by
    // point; see `TextureSample::mipFilter`.
    descriptor.mipFilter    = sample.mipFilter == TextureFilter::NEAREST
                                  ? MTLSamplerMipFilterNearest
                                  : MTLSamplerMipFilterLinear;
    id<MTLSamplerState> state = [device newSamplerStateWithDescriptor:descriptor];
    if (state == nil) return nil;
    samplers.emplace(key, state);
    return state;
}

id<MTLTexture> MetalRender::Impl::standInTexture(MetalDescriptorBinding::Image image)
{
    using Image          = MetalDescriptorBinding::Image;
    const auto index     = static_cast<std::size_t>(image);
    if (stand_in_textures[index] != nil) return stand_in_textures[index];
    MTLTextureDescriptor* d = [MTLTextureDescriptor new];
    d.width       = 1;
    d.height      = 1;
    d.pixelFormat = MTLPixelFormatRGBA8Unorm;
    d.usage       = MTLTextureUsageShaderRead;
    d.storageMode = MTLStorageModeShared;
    bool cleared_by_pass = false;
    switch (image) {
    case Image::D2:
    case Image::Other: d.textureType = MTLTextureType2D; break;
    case Image::D3: d.textureType = MTLTextureType3D; break;
    case Image::D2Ms:
        // A multisampled or depth texture cannot be written from the CPU: a one-off render
        // pass clears it, once per process lifetime of this renderer.
        d.textureType   = MTLTextureType2DMultisample;
        d.sampleCount   = 4;
        d.storageMode   = MTLStorageModePrivate;
        d.usage         = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
        cleared_by_pass = true;
        break;
    case Image::Depth2D:
        d.textureType   = MTLTextureType2D;
        d.pixelFormat   = MTLPixelFormatDepth32Float;
        d.storageMode   = MTLStorageModePrivate;
        d.usage         = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
        cleared_by_pass = true;
        break;
    }
    id<MTLTexture> texture = [device newTextureWithDescriptor:d];
    if (texture == nil) return nil;
    if (cleared_by_pass) {
        MTLRenderPassDescriptor* pass = [MTLRenderPassDescriptor renderPassDescriptor];
        if (image == Image::Depth2D) {
            pass.depthAttachment.texture     = texture;
            pass.depthAttachment.loadAction  = MTLLoadActionClear;
            pass.depthAttachment.storeAction = MTLStoreActionStore;
            pass.depthAttachment.clearDepth  = 0.0;
        } else {
            pass.colorAttachments[0].texture     = texture;
            pass.colorAttachments[0].loadAction  = MTLLoadActionClear;
            pass.colorAttachments[0].storeAction = MTLStoreActionStore;
            pass.colorAttachments[0].clearColor  = MTLClearColorMake(0, 0, 0, 0);
        }
        id<MTLCommandBuffer> command = [queue commandBuffer];
        [[command renderCommandEncoderWithDescriptor:pass] endEncoding];
        // Queued ahead of every frame that binds it; the queue runs command buffers in order.
        [command commit];
    } else {
        const uint32_t zero = 0;
        [texture replaceRegion:MTLRegionMake3D(0, 0, 0, 1, 1, 1)
                   mipmapLevel:0
                         slice:0
                     withBytes:&zero
                   bytesPerRow:4
                 bytesPerImage:4];
    }
    stand_in_textures[index] = texture;
    return texture;
}

id<MTLSamplerState> MetalRender::Impl::chromaSamplerFor(const TextureSample& sample)
{
    // The author's wrap modes with linear filtering. The pre-converted path
    // upsamples chroma linearly for every consumer, whatever filter the author
    // asked for on the colour image, so reproducing that here is what keeps a
    // one-to-one sample of either path landing on the same colour.
    TextureSample chroma = sample;
    chroma.magFilter     = TextureFilter::LINEAR;
    chroma.minFilter     = TextureFilter::LINEAR;
    return samplerFor(chroma);
}

void MetalRender::Impl::collectRuntimeImageKeys(Scene& scene)
{
    runtime_image_keys.clear();
    runtime_image_rings.clear();
    const auto* runtime_images =
        dynamic_cast<const RuntimeImageSource*>(scene.imageParser.get());
    if (runtime_images == nullptr) return;

    const auto note = [&](const std::string& key) {
        if (key.empty() || IsSpecTex(key)) return;
        if (! runtime_images->IsRuntimeImage(key)) return;
        if (std::find(runtime_image_keys.begin(), runtime_image_keys.end(), key) ==
            runtime_image_keys.end()) {
            runtime_image_keys.push_back(key);
        }
    };
    for (const auto& desc : descriptions) {
        for (const auto& key : desc.texture_keys) note(key);
        for (const auto& key : desc.cover_keys) note(key);
    }
}

bool MetalRender::Impl::coverShown(const ScenePassDescription& desc, std::size_t slot) const
{
    if (slot >= desc.cover_keys.size() || desc.cover_keys[slot].empty()) return false;
    const auto ring = runtime_image_rings.find(desc.cover_keys[slot]);
    return ring != runtime_image_rings.end() && ! ring->second.slots.empty() && ring->second.shows_cover;
}

void MetalRender::Impl::refreshRuntimeImages(Scene& scene)
{
    if (runtime_image_keys.empty()) return;
    auto* runtime_images = dynamic_cast<RuntimeImageSource*>(scene.imageParser.get());
    if (runtime_images == nullptr) return;

    const std::size_t slot = static_cast<std::size_t>(frame_slot) % kFramesInFlight;
    for (const auto& key : runtime_image_keys) {
        auto& ring = runtime_image_rings[key];
        // The version alone answers "is anything different?", so the common
        // case -- a text layer whose text, font and size have not moved -- costs
        // one integer comparison and touches no pixels at all.
        const uint64_t version = runtime_images->Version(key);
        ring.version           = version;
        if (version != 0 && slot < ring.slot_versions.size() &&
            ring.slot_versions[slot] == version) {
            continue;
        }

        // Only now is the image itself fetched. `Parse` on a name this source
        // does not own would fall through to the file parser and decode from
        // disk, which is why only keys it owns are ever asked.
        auto parsed = runtime_images->Parse(key);
        if (parsed == nullptr || parsed->slots.empty() || parsed->slots.front().mipmaps.empty()) {
            continue;
        }
        const auto& source = parsed->slots.front();
        const auto& mipmap = source.mipmaps.front();
        if (mipmap.data == nullptr || mipmap.width <= 0 || mipmap.height <= 0) continue;

        // Pixels the runtime rasterised are never blocks. The picture a cover
        // slot shows while no cover exists is the author's own file, which may
        // be block-compressed and carry a mip chain, so both are offered.
        MTLPixelFormat format {};
        uint32_t       bytes_per_pixel = 0;
        uint32_t       block_bytes     = 0;
        if (! ToMetalImageFormat(parsed->header.format, device.supportsBCTextureCompression,
                                 format, bytes_per_pixel, block_bytes)) {
            continue;
        }

        const auto width  = static_cast<uint32_t>(mipmap.width);
        const auto height = static_cast<uint32_t>(mipmap.height);
        const auto levels = static_cast<uint32_t>(ImageTextureLevels(source.mipmaps.size(), width, height));
        if (ring.slots.size() != kFramesInFlight || ring.width != width ||
            ring.height != height || ring.format != format || ring.levels != levels) {
            // A new size or format needs new images. The ones being replaced
            // are released here and stay alive exactly as long as the command
            // buffers that reference them, which retain what they encode.
            std::vector<id<MTLTexture>> rebuilt;
            rebuilt.reserve(kFramesInFlight);
            for (NSUInteger f = 0; f < kFramesInFlight; ++f) {
                MTLTextureDescriptor* descriptor =
                    [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
                                                                       width:(NSUInteger)width
                                                                      height:(NSUInteger)height
                                                                   mipmapped:levels > 1];
                if (levels > 1) descriptor.mipmapLevelCount = levels;
                descriptor.usage       = MTLTextureUsageShaderRead;
                descriptor.storageMode = MTLStorageModeShared;
                id<MTLTexture> texture = [device newTextureWithDescriptor:descriptor];
                if (texture == nil) break;
                rebuilt.push_back(texture);
            }
            if (rebuilt.size() != kFramesInFlight) continue;
            ring.slots           = std::move(rebuilt);
            ring.slot_versions.assign(kFramesInFlight, 0);
            ring.width           = width;
            ring.height          = height;
            ring.format          = format;
            ring.bytes_per_pixel = bytes_per_pixel;
            ring.block_bytes     = block_bytes;
            ring.levels          = levels;
        }

        // The sampler follows the image the name shows now: a cover slot shows its author's picture, sampled as the
        // file says, and then a track's cover, clamped and linear.
        ring.sample = parsed->header.sample;

        // Into the texture the next frame owns, never one a queued command
        // buffer is still reading. A level the image does not hold stays as it was.
        if (! UploadImageLevels(ring.slots[slot], source, bytes_per_pixel, block_bytes)) continue;
        ring.slot_versions[slot] = version;
        ring.shows_cover         = ! RuntimeImageSource::IsEmptyCover(*parsed);
        ++runtime_image_uploads;
    }
}

// Cookie files are imported while preparing the graph, including currently hidden or
// out-of-budget lights. Selection changes must never parse/upload files inside a draw.
void MetalRender::Impl::prepareLightCookies(Scene& scene)
{
    if (!cookie_sources_ready) {
        for (const auto& light : scene.lights) {
            if (!light || light->cookie().empty()) continue;
            if (resolveTexture(scene, light->cookie(), nullptr) == nil)
                images.try_emplace(light->cookie()); // retain a failed import, not a per-frame retry
        }
        cookie_sources_ready = true;
    }
    refreshLightCookie(scene);
}

void MetalRender::Impl::refreshLightCookie(Scene& scene)
{
    const SceneLight* chosen = scene.shadows.cookie_light;
    if (cookie_binding_ready && bound_cookie_light == chosen) return;
    bound_cookie_light = chosen;
    cookie_binding_ready = true;
    TextureSample sample {};
    light_cookie_texture = nil;
    if (chosen != nullptr && !chosen->cookie().empty()) {
        light_cookie_texture = resolveTexture(scene, chosen->cookie(), nullptr);
        if (const auto found = scene.textures.find(chosen->cookie()); found != scene.textures.end())
            sample = found->second.sample;
    }
    if (light_cookie_texture == nil) light_cookie_texture = standInTexture(MetalDescriptorBinding::Image::D2);
    sample.wrapS = sample.wrapT = TextureWrap::CLAMP_TO_BORDER;
    sample.maxAnisotropy = 1;
    light_cookie_sampler = samplerFor(sample);
}

id<MTLTexture> MetalRender::Impl::resolveTexture(Scene& scene, const std::string& key,
                                                 id<MTLSamplerState>* sampler_out, int image_slot)
{
    if (key.empty()) return nil;
    const auto pick = [image_slot](const std::vector<id<MTLTexture>>& slots) -> id<MTLTexture> {
        if (slots.empty()) return nil;
        if (image_slot < 0 || static_cast<std::size_t>(image_slot) >= slots.size()) {
            return slots.front();
        }
        return slots[static_cast<std::size_t>(image_slot)];
    };

    // A video key never reaches the image parser: its placeholder still would
    // be uploaded once and then bound forever in place of the decoded frame.
    if (video.owns(key)) {
        if (sampler_out != nullptr) {
            const auto found = scene.textures.find(key);
            *sampler_out     = samplerFor(found != scene.textures.end() ? found->second.sample
                                                                       : TextureSample {});
        }
        return video.texture(key);
    }

    if (auto target = targets.find(key); target != targets.end()) {
        if (sampler_out != nullptr) {
            const auto* render_target = scene.FindRenderTarget(key);
            *sampler_out = samplerFor(render_target != nullptr ? render_target->sample
                                                               : TextureSample {});
        }
        return target->second;
    }

    // A replaceable image never reaches the importer below: it has no file to
    // read, and its pixels are whatever the runtime last produced.
    if (auto ring = runtime_image_rings.find(key);
        ring != runtime_image_rings.end() && ! ring->second.slots.empty()) {
        if (sampler_out != nullptr) *sampler_out = samplerFor(ring->second.sample);
        return ring->second.slots[static_cast<std::size_t>(frame_slot) % kFramesInFlight];
    }

    if (auto image = images.find(key); image != images.end()) {
        if (sampler_out != nullptr) {
            const auto found = scene.textures.find(key);
            *sampler_out     = samplerFor(found != scene.textures.end() ? found->second.sample
                                                                       : TextureSample {});
        }
        return pick(image->second);
    }

    if (IsSpecTex(key)) {
        if (scene.shadows.cookie_features && key == kLightCookieAlias) {
            if (sampler_out != nullptr) *sampler_out = light_cookie_sampler;
            return light_cookie_texture;
        }
        // A spec texture with no allocation is a render target the graph never
        // produced. Treated as missing rather than substituted.
        return nil;
    }

    if (scene.imageParser == nullptr) return nil;
    auto parsed = scene.imageParser->Parse(key);
    if (parsed == nullptr || parsed->slots.empty() || parsed->slots.front().mipmaps.empty()) {
        return nil;
    }

    MTLPixelFormat format {};
    uint32_t       bytes_per_pixel = 0;
    uint32_t       block_bytes     = 0;
    if (! ToMetalImageFormat(parsed->header.format, device.supportsBCTextureCompression, format,
                             bytes_per_pixel, block_bytes)) {
        return nil;
    }

    // Every slot for a sprite sheet, the first one for anything else. A sheet
    // whose frames are spread over several images names the one it wants
    // through the frame's `imageId`, and importing only one would play the whole animation
    // out of the first sheet. A texture that is not a sheet has no way to reach
    // a second slot, so uploading one would be memory nothing can sample.
    const auto  scene_texture = scene.textures.find(key);
    const bool  is_sprite =
        scene_texture != scene.textures.end() ? scene_texture->second.isSprite
                                              : parsed->header.isSprite;
    const std::size_t wanted = is_sprite ? parsed->slots.size() : 1;
    std::vector<id<MTLTexture>> slot_textures;
    slot_textures.reserve(wanted);
    for (std::size_t slot_index = 0; slot_index < wanted; ++slot_index) {
        const auto& slot = parsed->slots[slot_index];
        if (slot.mipmaps.empty() || slot.width <= 0 || slot.height <= 0) break;
        // Block-compressed volumes are not a thing the reference loads either.
        if (slot.depth > 1 && block_bytes > 0) break;
        // The same picture on the same GPU is one texture, whichever display asked: a texture
        // another display holds is bound as it is, once its pixels are confirmed equal to the
        // ones parsed here.
        SharedImageRequest request;
        request.device          = device;
        request.name            = key;
        request.slot_index      = slot_index;
        request.format          = format;
        request.slot            = &slot;
        request.bytes_per_pixel = bytes_per_pixel;
        request.block_bytes     = block_bytes;
        request.depth           = static_cast<uint32_t>(std::max(slot.depth, 1));
        request.queue           = queue;
        id<MTLTexture> texture = SharedImageCache::shared().import(request, [&]() -> id<MTLTexture> {
            return MakeImageTexture(device, format, slot, bytes_per_pixel, block_bytes);
        });
        if (texture == nil) break;
        slot_textures.push_back(texture);
    }
    if (slot_textures.empty()) return nil;

    const auto inserted = images.emplace(key, std::move(slot_textures)).first;
    if (sampler_out != nullptr) {
        const auto found = scene.textures.find(key);
        *sampler_out     = samplerFor(found != scene.textures.end() ? found->second.sample
                                                                   : parsed->header.sample);
    }
    return pick(inserted->second);
}

id<MTLRenderPipelineState> MetalRender::Impl::pipelineFor(
    const MetalPipelineKey& key, const std::vector<SceneMetalStage>& stages,
    MTLVertexDescriptor* vertex_descriptor)
{
    std::string error;
    id<MTLRenderPipelineState> state = MetalProgramCache::shared().pipelineFor(
        device, key, stages, vertex_descriptor, pipeline_archive_root, &error);
    if (state == nil && ! error.empty()) last_error = std::move(error);
    return state;
}

void MetalRender::SetPipelineArchivePath(std::string_view path)
{
    if (pImpl == nullptr) return;
    pImpl->pipeline_archive_root = std::string(path);
}

/// Sizes every render target.
///
/// The three sizings are different questions and must not be flattened into
/// one. A screen-bound target follows the raster extent; a target the author
/// sized directly -- an effect ping-pong buffer, a fixed-fraction scratch
/// buffer -- follows the internal render scale from its own authored size; a
/// bound target follows a fraction of the target it names. An author's
/// half-resolution blur buffer at 50% internal scale is therefore a quarter of
/// the canvas in each axis, which is what makes the two scales compose instead
/// of one overwriting the other.
void MetalRender::Impl::resolveTargetSizes(Scene& scene)
{
    const Extent2D fallback { std::max<uint32_t>(1, output_width),
                              std::max<uint32_t>(1, output_height) };
    render::SceneRasterSurface surface {
        .display_scale_factor = NormalizeScaleFactor(display_scale_factor),
        .max_dimension        = MaxTextureDimension(device),
    };
    // HDR frames to the output rectangle; SDR to the window of its cover raster that the
    // composition reads, or not at all.
    raster_window         = scene.hdr ? render::SceneRasterWindow {}
                                      : planRasterWindow(scene, fallback, surface);
    raster_window_stale   = false;
    raster_window_applies = sdrRasterWindowApplies(scene);
    scene.display_framed  = scene.hdr ? usesDisplayFraming(scene) : raster_window.Framed();
    refreshRasterFraming(scene);
    if (raster_window.Framed()) surface.window = raster_window.size;
    const auto extents = render::ResolveScreenBoundRenderTargetSizes(scene, fallback, surface);
    const auto render_scale = render::ResolveSceneRenderScale(scene);
    raster_width            = std::max(1u, extents.raster.width);
    raster_height           = std::max(1u, extents.raster.height);

    // Resolve a binding chain before applying internal scale. A single map walk can
    // otherwise read its parent's old physical size, or a size another entry already
    // scaled. Screen-bound targets and unscaled atlases already have physical sizes.
    struct TargetExtent {
        enum class State { Visiting, Ready, Invalid } state { State::Visiting };
        Extent2D size {};
        bool physical { false };
    };
    std::unordered_map<SceneRenderTarget*, TargetExtent> sizes;
    sizes.reserve(scene.renderTargets.size());
    const auto resolve = [&](auto&& self, const std::string& name, SceneRenderTarget& target)
        -> const TargetExtent* {
        const auto [entry, inserted] = sizes.try_emplace(&target);
        auto& result = entry->second;
        if (!inserted) return result.state == TargetExtent::State::Ready ? &result : nullptr;
        if (name == SpecTex_Default || target.unscaled || (target.bind.enable && target.bind.screen)) {
            result.size = { uint32_t(std::max(1, target.width)), uint32_t(std::max(1, target.height)) };
            result.physical = true;
        } else if (target.bind.enable) {
            const auto parent = scene.renderTargets.find(target.bind.name);
            const auto* source = parent == scene.renderTargets.end()
                ? nullptr : self(self, parent->first, parent->second);
            if (source == nullptr) {
                result.state = TargetExtent::State::Invalid;
                return nullptr; // missing source or a cycle; never follow a partial size
            }
            result.size = {
                uint32_t(render::ResolveScreenBoundRenderTargetDimension(source->size.width, target.bind.scale)),
                uint32_t(render::ResolveScreenBoundRenderTargetDimension(source->size.height, target.bind.scale)) };
            result.physical = source->physical;
        } else {
            render::ResolveRenderScaledSize(target, 1.0); // latch or recover its authored extent
            result.size = { uint32_t(target.width), uint32_t(target.height) };
        }
        result.state = TargetExtent::State::Ready;
        return &result;
    };
    for (auto& [name, target] : scene.renderTargets) resolve(resolve, name, target);
    for (const auto& [target, resolved] : sizes) {
        if (resolved.state != TargetExtent::State::Ready) continue;
        target->use_authored_resolution = !resolved.physical;
        if (resolved.physical) {
            target->width = int32_t(resolved.size.width);
            target->height = int32_t(resolved.size.height);
        } else {
            target->authored_width = int32_t(resolved.size.width);
            target->authored_height = int32_t(resolved.size.height);
            render::ResolveRenderScaledSize(*target, render_scale);
        }
        if (surface.max_dimension > 0 &&
            (static_cast<uint32_t>(std::max(1, target->width)) > surface.max_dimension ||
             static_cast<uint32_t>(std::max(1, target->height)) > surface.max_dimension)) {
            const auto capped = render::CapRasterExtent(
                { static_cast<uint32_t>(std::max(1, target->width)),
                  static_cast<uint32_t>(std::max(1, target->height)) },
                surface.max_dimension);
            target->width  = static_cast<int32_t>(capped.width);
            target->height = static_cast<int32_t>(capped.height);
        }
    }

    for (auto& [name, target] : scene.renderTargets) {
        (void)name;
        if (! target.has_mipmap) continue;
        const auto smaller = std::max(1, std::min(target.width, target.height));
        target.mipmap_level =
            std::max(3u, static_cast<uint32_t>(std::floor(std::log2(smaller)))) - 2u;
    }
}

static std::unordered_set<std::string> ReferencedRenderTargets(
    const Scene& scene, const std::vector<ScenePassDescription>& descriptions)
{
    std::unordered_set<std::string> keys;
    keys.insert(scene.ResolveRenderTargetName(SpecTex_Default));
    for (const auto& description : descriptions) {
        if (! description.target_key.empty()) keys.insert(description.target_key);
        if (! description.source_key.empty()) keys.insert(description.source_key);
        for (const auto& texture : description.texture_keys) {
            if (! texture.empty()) keys.insert(texture);
        }
    }
    return keys;
}

id<MTLTexture> MetalRender::Impl::newSceneTarget(const std::string&       name,
                                                 const SceneRenderTarget& target)
{
    const NSUInteger levels = std::max<uint32_t>(1, target.mipmap_level);
    MTLTextureDescriptor* descriptor = [MTLTextureDescriptor
        texture2DDescriptorWithPixelFormat:SceneTargetFormat(target.format)
                                     width:(NSUInteger)target.width
                                    height:(NSUInteger)target.height
                                 mipmapped:levels > 1];
    descriptor.mipmapLevelCount = levels;
    descriptor.usage            = kRenderTargetUsage;
    // Private, never memoryless. A later pass, the presentation draw and a
    // poster capture all read these after the pass that wrote them has
    // ended, so their contents have to survive the render pass.
    descriptor.storageMode = MTLStorageModePrivate;
    id<MTLTexture> texture = [device newTextureWithDescriptor:descriptor];
    if (texture != nil) texture.label = [NSString stringWithUTF8String:name.c_str()];
    return texture;
}

void MetalRender::Impl::holdTargetsForRebuild()
{
    held_targets.clear();
    held_ms_targets.clear();
    if (! frame_drawn) return;
    held_ms_targets = ms_targets;
    std::unordered_map<const void*, uint32_t> owned_per_texture;
    for (const auto& name : owned_targets) {
        const auto found = targets.find(name);
        if (found != targets.end() && found->second != nil) {
            ++owned_per_texture[(__bridge const void*)found->second];
        }
    }
    for (const auto& name : owned_targets) {
        const auto found = targets.find(name);
        if (found == targets.end() || found->second == nil) continue;
        if (owned_per_texture[(__bridge const void*)found->second] != 1) continue;
        held_targets.emplace(name, found->second);
    }
    // A copy trade's source left stale for the next frame's first pass on it: a graph that
    // carried it over would start from that. One the plan can restore is restored, ahead of
    // the next frame on this queue; one whose first pass always clears it is not held.
    // An image a left-out clear left as it was is given that clear, the same way.
    if (! hidden_stale.empty() ||
        std::any_of(feedback_swaps.begin(), feedback_swaps.end(), [](const FeedbackSwap& swap) {
            return swap.valid && swap.stale;
        })) {
        id<MTLCommandBuffer> command = [queue commandBuffer];
        settleCopyTrades(command);
        settleHiddenClears(command);
        [command commit];
    }
    for (const auto& swap : feedback_swaps) {
        if (swap.valid && swap.deferred && ! swap.reader_in_frame && ! swap.restores)
            held_targets.erase(swap.source_key);
    }
}

void MetalRender::Impl::selectSampleCounts(Scene& scene)
{
    target_samples.clear();
    scene.effective_msaa = 0;
    uint32_t supported_mask = 0;
    const auto supported = [this, &supported_mask](uint32_t requested) {
        if (supported_mask == 0) {
            supported_mask = 1;
            for (const uint32_t count : { 2u, 4u, 8u })
                if ([device supportsTextureSampleCount:count]) supported_mask |= count;
        }
        return SelectSceneSampleCount(requested, supported_mask);
    };
    const auto output = scene.ResolveRenderTargetName(SpecTex_Default);
    for (const auto& desc : descriptions) {
        if (scene.transparent_sorting && desc.sort_owner && (desc.kind == MetalPassKind::Copy ||
            (desc.kind == MetalPassKind::Clear && desc.target_key != output)))
            sorting_sample_targets.insert(desc.target_key);
    }
    for (auto& desc : descriptions) {
        if (desc.kind != MetalPassKind::CustomShader && desc.kind != MetalPassKind::Clear) continue;
        if (desc.depth_only) continue;
        if (desc.kind == MetalPassKind::Clear) {
            if (const auto* spec = scene.FindRenderTarget(desc.target_key))
                desc.samples = rg::NormalizeSampleCount(spec->sample_count);
        }
        if (desc.sort_owner && !desc.force_single_sample && sorting_sample_targets.contains(desc.target_key)) {
            if (const auto* spec = scene.FindRenderTarget(desc.target_key)) {
                const auto maximum = supported(rg::NormalizeSampleCount(spec->sample_count));
                if (maximum > 1) target_samples[desc.target_key] = maximum;
            }
        }
        if (desc.samples <= 1) continue;
        const auto known = target_samples.find(desc.target_key);
        const uint32_t actual = known == target_samples.end() ? supported(desc.samples) : known->second;
        desc.samples = actual;
        if (actual <= 1) continue;
        target_samples.insert_or_assign(desc.target_key, actual);
        if (desc.target_key == output) scene.effective_msaa = actual;
    }
    if (const auto found = target_samples.find(output); found != target_samples.end())
        scene.effective_msaa = found->second;
}

bool MetalRender::Impl::prepareTargets(Scene& scene)
{
    targets.clear();
    ms_targets.clear();
    owned_targets.clear();
    preserved_targets.clear();
    const auto required = ReferencedRenderTargets(scene, descriptions);
    const auto take_held = [&](const std::string& key, const SceneRenderTarget& spec) -> id<MTLTexture> {
        const auto found = held_targets.find(key);
        if (found == held_targets.end() || found->second == nil) return nil;
        id<MTLTexture> texture = found->second;
        held_targets.erase(found);
        const NSUInteger levels = std::max<uint32_t>(1, spec.mipmap_level);
        if (texture.width != static_cast<NSUInteger>(spec.width) ||
            texture.height != static_cast<NSUInteger>(spec.height) ||
            texture.pixelFormat != SceneTargetFormat(spec.format) ||
            texture.mipmapLevelCount != levels) {
            return nil;
        }
        return texture;
    };

    // Carried-over targets claim their held textures first: a link that just
    // became carried over in this rebuild inherits the source layer's composite
    // from the frame before the rebuild.
    for (const auto& [name, target] : scene.renderTargets) {
        if (! required.contains(name) || ! target.carriesPreviousFrame) continue;
        if (target.width <= 0 || target.height <= 0 || target_aliases.count(name) != 0) continue;
        id<MTLTexture> texture = take_held(name, target);
        if (texture == nil && IsSpecLinkTex(name)) {
            texture = take_held(LayerCompositeTargetKey(ParseLinkTex(name)), target);
        }
        if (texture == nil) continue;
        targets.emplace(name, texture);
        owned_targets.insert(name);
        preserved_targets.insert((__bridge const void*)texture);
    }

    for (const auto& [name, target] : scene.renderTargets) {
        if (! required.contains(name) || targets.count(name) != 0) continue;
        if (target.width <= 0 || target.height <= 0) continue;
        // An aliased destination shares its source's texture, so it must not
        // get one of its own. Resolved after the loop, because the source may
        // be allocated later than the destination is visited.
        if (target_aliases.count(name) != 0) continue;
        id<MTLTexture> texture = nil;
        if (std::string_view(name).starts_with(WE_IMAGE_LAYER_COMPOSITE_PREFIX)) {
            texture = take_held(name, target);
            if (texture != nil) preserved_targets.insert((__bridge const void*)texture);
        }
        if (texture == nil) texture = newSceneTarget(name, target);
        if (texture == nil) {
            return fail("a render target could not be allocated");
        }
        targets.emplace(name, texture);
        owned_targets.insert(name);
    }
    // Alias chains are resolved by walking to a key that is not itself an
    // alias. The walk is bounded by the number of aliases, so a cycle the
    // planner could never produce still cannot hang the compile; a destination
    // whose source was never allocated simply keeps no entry, and every read of
    // it fails the way a missing target already does.
    for (const auto& [destination, source] : target_aliases) {
        std::string root = source;
        for (std::size_t step = 0; step <= target_aliases.size(); ++step) {
            const auto next = target_aliases.find(root);
            if (next == target_aliases.end()) break;
            root = next->second;
        }
        const auto found = targets.find(root);
        if (found == targets.end()) continue;
        targets.emplace(destination, found->second);
    }
    for (const auto& [key, samples] : target_samples) {
        const auto resolved = targets.find(key);
        if (resolved == targets.end()) continue;
        id<MTLTexture> texture = nil;
        if (const auto held = held_ms_targets.find(key); held != held_ms_targets.end()) {
            auto prior = held->second;
            if (prior.width == resolved->second.width && prior.height == resolved->second.height &&
                prior.pixelFormat == resolved->second.pixelFormat && prior.sampleCount == samples) {
                texture = prior;
                preserved_targets.insert((__bridge const void*)texture);
            }
        }
        if (texture == nil) {
            auto descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:resolved->second.pixelFormat
                                     width:resolved->second.width height:resolved->second.height mipmapped:NO];
            descriptor.textureType = MTLTextureType2DMultisample;
            descriptor.sampleCount = samples;
            descriptor.storageMode = MTLStorageModePrivate;
            descriptor.usage = kRenderTargetUsage;
            texture = [device newTextureWithDescriptor:descriptor];
        }
        if (texture == nil) return fail("a multisampled scene target could not be allocated");
        texture.label = [NSString stringWithFormat:@"%s/msaa", key.c_str()];
        ms_targets.emplace(key, texture);
    }
    if (targets.find(scene.ResolveRenderTargetName(SpecTex_Default)) == targets.end()) {
        return fail("the scene has no output image");
    }
    return clearTargetsOnce(scene);
}

bool MetalRender::Impl::prepareDepthTargets()
{
    depth_targets.clear();
    ms_depth_targets.clear();
    for (const auto& desc : descriptions) {
        if ((!desc.depth_test && !desc.scene_depth_attachment && !desc.shares_depth_attachment) ||
            desc.depth_only) continue;
        std::vector<uint32_t> counts { desc.samples };
        if (desc.sort_owner && !desc.force_single_sample && sorting_sample_targets.contains(desc.target_key) && target_samples.contains(desc.target_key)) {
            counts = {1u, target_samples.at(desc.target_key)};
        }
        for (const auto count : counts) {
        auto& table = count > 1 ? ms_depth_targets : depth_targets;
        if (table.contains(desc.target_key)) continue;
        const auto color = targets.find(desc.target_key);
        if (color == targets.end() || color->second == nil)
            return fail("a depth-tested pass targets an image that does not exist");
        if (count == 1 && desc.target_key == std::string(SpecTex_Default) &&
            targets.contains("_rt_volumetricsBack")) {
            table.emplace(desc.target_key,targets.at("_rt_volumetricsBack"));
            continue;
        }
        auto descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float
                                     width:color->second.width height:color->second.height mipmapped:NO];
        if (count > 1) descriptor.textureType = MTLTextureType2DMultisample;
        descriptor.sampleCount = count;
        descriptor.usage = MTLTextureUsageRenderTarget;
        descriptor.storageMode = MTLStorageModePrivate;
        id<MTLTexture> texture = [device newTextureWithDescriptor:descriptor];
        if (texture == nil) return fail("a depth attachment could not be allocated");
        texture.label = [NSString stringWithFormat:@"%s/depth-%u", desc.target_key.c_str(), count];
        table.emplace(desc.target_key, texture);
        }
    }
    return true;
}

void MetalRender::Impl::refreshPassTargets(Scene& scene)
{
    const auto lookup = [](const std::unordered_map<std::string, id<MTLTexture>>& table,
                           const std::string& key) -> id<MTLTexture> {
        if (key.empty()) return nil;
        const auto found = table.find(key);
        return found != table.end() ? found->second : nil;
    };
    pass_targets.assign(descriptions.size(), nil);
    pass_depths.assign(descriptions.size(), nil);
    pass_reads_own_target.assign(descriptions.size(), uint8_t { 0 });
    for (std::size_t i = 0; i < descriptions.size(); ++i) {
        const auto&    desc   = descriptions[i];
        id<MTLTexture> target = lookup(targets, desc.target_key);
        pass_targets[i]       = target;
        const bool reflection_clear = desc.kind == MetalPassKind::Clear &&
            desc.reflection_pass && desc.target_key == kReflectionTarget;
        if (!desc.depth_only && ((i < prepared.size() && (prepared[i].depth_test || desc.scene_depth_attachment ||
                                                           desc.shares_depth_attachment)) || reflection_clear)) {
            // Reuse a depth attachment only when a real draw already required it.
            // The reflection's colour clear and its first depth draw can then
            // share an encoder, and both attachments are cleared together.
            pass_depths[i] = lookup(desc.samples > 1 ? ms_depth_targets : depth_targets, desc.target_key);
        }
        if (target == nil) continue;
        // Through the table, not by name: a key the copy plan folded onto
        // another shares that key's image.
        for (const auto& key : desc.texture_keys) {
            if (lookup(targets, key) != target) continue;
            pass_reads_own_target[i] = 1;
            break;
        }
    }
    scene_output_key    = scene.ResolveRenderTargetName(SpecTex_Default);
    scene_output_target = lookup(targets, scene_output_key);
    planAttachmentStores();
    noop_draws.assign(descriptions.size(), uint8_t { 0 });
    noop_candidates.clear();
    for (std::size_t i = 0; i < prepared.size() && i < descriptions.size(); ++i) {
        if (prepared[i].noop.candidate) noop_candidates.push_back(i);
    }
    planHiddenWork(scene);
    // An image no name holds any more is nobody's to settle.
    std::erase_if(hidden_stale, [this](const auto& entry) {
        return std::none_of(targets.begin(), targets.end(),
                            [&entry](const auto& target) { return target.second == entry.first; });
    });
    pass_labels.clear();
    pass_short_labels.clear();
    if (GpuLabelsEnabled()) {
        pass_labels.reserve(descriptions.size());
        pass_short_labels.reserve(descriptions.size());
        for (std::size_t i = 0; i < descriptions.size(); ++i) {
            pass_labels.push_back(GpuPassLabel(descriptions[i], pass_targets[i]));
            pass_short_labels.push_back(descriptions[i].name + GpuPassOwnerLabel(descriptions[i]));
        }
    }
}

void MetalRender::Impl::planAttachmentStores()
{
    depth_last_use.clear();
    sampled_depths.clear();
    multisample_use.clear();
    // Every pass counts, drawn this frame or not: a hidden or reused later user still has to
    // find what the earlier ones left.
    for (std::size_t position = 0; position < descriptions.size(); ++position) {
        const auto  i    = passAt(position);
        const auto& desc = descriptions[i];
        // A draw that only shares the attachment reads nothing it holds.
        if (i < pass_depths.size() && pass_depths[i] != nil && ! desc.shares_depth_attachment)
            depth_last_use[(__bridge const void*)pass_depths[i]] = position;
        if (desc.samples <= 1 || desc.depth_only || desc.target_key.empty()) continue;
        const auto ms = ms_targets.find(desc.target_key);
        if (ms == ms_targets.end() || ms->second == nil) continue;
        const auto [use, first] = multisample_use.try_emplace((__bridge const void*)ms->second);
        use->second.last = position;
        if (! first) continue;
        // The next frame's first pass on these samples clears them only when it is a clear that
        // always runs: a conditional clear, or a draw with no input, may not.
        const bool clears = desc.load_action == MetalLoadAction::Clear && ! desc.conditional_scene_clear &&
                            (i >= prepared.size() || ! prepared[i].unproduced_input);
        use->second.carried = ! clears;
    }
    // A depth image a pass may also sample (the volumetrics depth) is kept whatever the passes do.
    for (const auto& [key, texture] : targets) {
        (void)key;
        if (texture != nil && depth_last_use.contains((__bridge const void*)texture))
            sampled_depths.insert((__bridge const void*)texture);
    }
}

bool MetalRender::Impl::depthNeededAfter(id<MTLTexture> depth, std::size_t position) const
{
    const auto* key = (__bridge const void*)depth;
    if (sampled_depths.contains(key)) return true;
    const auto last = depth_last_use.find(key);
    // Each frame's first render pass on a depth attachment clears it, so nothing carries over.
    return last == depth_last_use.end() || last->second > position;
}

bool MetalRender::Impl::multisampleNeededAfter(id<MTLTexture> attachment, std::size_t position) const
{
    const auto use = multisample_use.find((__bridge const void*)attachment);
    return use == multisample_use.end() || use->second.last > position || use->second.carried;
}

void MetalRender::Impl::prepareOverwriteProof(const ScenePassDescription& desc, PreparedPass& out,
                                              const PositionAttribute& position) const
{
    auto& proof = out.overwrite;
    proof = {};
    const auto& reflection = out.reflection;
    if (!reflection.vertex_position) return;
    const auto blend = ToMetalBlendState(desc.blend, desc.alpha_rule, 1);
    const bool overwrite = reflection.fragment_always_writes && !desc.depth_only && !desc.depth_test &&
        !desc.depth_write && !desc.scene_depth_attachment && desc.write_alpha &&
        desc.cull_mode == MetalCullMode::None && desc.viewport == std::array<float, 4> {0, 0, 1, 1} &&
        BlendReplacesDestination(blend);
    if (!overwrite && reflection.framebuffer_slot < 0) return;
    if (out.dynamic_mesh || ! position.provided || position.stride == 0) return;
    if (position.format != "r32g32b32_sfloat" && position.format != "r32g32b32a32_sfloat") return;
    if (const auto& matrix = reflection.vertex_position->matrix; ! matrix.empty()) {
        const auto* block  = reflection.uniformBlock();
        const auto* member = reflection.member(matrix);
        if (block == nullptr || member == nullptr || member->element_count != 16 ||
            member->array_count != 0 || member->size < 64 || member->offset + 64 > block->size) {
            return;
        }
        proof.matrix_offset = static_cast<int32_t>(member->offset);
    }

    // The two triangles the draw issues, exactly as the encode loop draws them.
    std::array<uint32_t, 6> indices {};
    if (out.index_buffer != nil && out.index_count > 0) {
        if (out.index_count != 6) return;
        if (! out.draw_ranges.empty() &&
            (out.draw_ranges.size() != 1 || out.draw_ranges[0].indexOffset != 0 ||
             out.draw_ranges[0].indexCount != 6)) {
            return;
        }
        if (out.index_buffer.length < 6 * out.index_element_size) return;
        const auto* bytes = static_cast<const uint8_t*>(out.index_buffer.contents);
        for (std::size_t k = 0; k < 6; ++k) {
            if (out.index_type == MTLIndexTypeUInt16) {
                uint16_t value = 0;
                std::memcpy(&value, bytes + k * sizeof(uint16_t), sizeof(value));
                indices[k] = value;
            } else {
                std::memcpy(&indices[k], bytes + k * sizeof(uint32_t), sizeof(uint32_t));
            }
        }
    } else if (out.index_buffer == nil && out.vertex_count == 4) {
        indices = { 0, 1, 2, 1, 2, 3 };
    } else {
        return;
    }
    std::vector<uint32_t> corners;
    for (std::size_t k = 0; k < 6; ++k) {
        auto found = std::find(corners.begin(), corners.end(), indices[k]);
        if (found == corners.end()) {
            if (corners.size() == 4) return;
            corners.push_back(indices[k]);
            found = corners.end() - 1;
        }
        proof.quad.triangles[k / 3][k % 3] = static_cast<uint8_t>(found - corners.begin());
    }
    if (corners.size() != 4 || position.buffer >= out.vertex_buffers.size()) return;
    id<MTLBuffer> vertices = out.vertex_buffers[position.buffer];
    if (vertices == nil) return;
    const auto* bytes = static_cast<const uint8_t*>(vertices.contents);
    for (std::size_t c = 0; c < 4; ++c) {
        const std::size_t at = std::size_t(corners[c]) * position.stride + position.offset;
        if (at + 3 * sizeof(float) > vertices.length) return;
        std::memcpy(proof.quad.corners[c].data(), bytes + at, 3 * sizeof(float));
    }
    proof.blends    = blend.blending_enabled;
    proof.candidate = overwrite;
    out.fetch_quad = reflection.framebuffer_slot >= 0 && IsRectangleSplitOnDiagonal(proof.quad);
}

bool MetalRender::Impl::passOverwritesTarget(std::size_t index, id<MTLTexture> attachment,
                                             const uint8_t* uniform_base)
{
    if (! OverwriteLoadElisionSwitch().load(std::memory_order_relaxed)) return false;
    if (index >= prepared.size() || attachment == nil) return false;
    auto&       pass  = prepared[index];
    auto&       proof = pass.overwrite;
    const auto& desc  = descriptions[index];
    if (! proof.candidate || ! passDraws(index)) return false;
    // One sample, no depth, the ordinary program, and not sampling the image it draws into.
    if (desc.samples != 1 || attachment.sampleCount != 1) return false;
    // A draw that only shares its target's depth attachment tests nothing against it.
    if (index < pass_depths.size() && pass_depths[index] != nil && ! desc.shares_depth_attachment) return false;
    if (index < pass_reads_own_target.size() && pass_reads_own_target[index] != 0) return false;
    if (pass.fetch_active) return false;
    if (index < video_plane_active.size() && video_plane_active[index] != 0) return false;
    if (proof.blends && ! HoldsOnlyFiniteValues(attachment.pixelFormat)) return false;
    // The viewport the encode loop sets is the whole image.
    const auto width  = static_cast<uint32_t>(attachment.width);
    const auto height = static_cast<uint32_t>(attachment.height);
    if (std::lround(desc.viewport[0] * desc.target_width) != 0 ||
        std::lround(desc.viewport[1] * desc.target_height) != 0 ||
        std::lround(desc.viewport[2] * desc.target_width) != static_cast<long>(width) ||
        std::lround(desc.viewport[3] * desc.target_height) != static_cast<long>(height)) {
        return false;
    }
    // This frame's matrix, as the GPU will read it: the uniforms were written before the loop.
    std::array<float, 16> matrix { 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 };
    if (proof.matrix_offset >= 0) {
        if (uniform_base == nullptr || pass.uniform_size == 0) return false;
        std::memcpy(matrix.data(), uniform_base + pass.uniform_offset + proof.matrix_offset, sizeof(matrix));
    }
    if (! proof.memo_valid || proof.memo_width != width || proof.memo_height != height ||
        std::memcmp(proof.memo_matrix.data(), matrix.data(), sizeof(matrix)) != 0) {
        proof.memo_covers = QuadCoversViewport(proof.quad, matrix, width, height);
        proof.memo_matrix = matrix;
        proof.memo_width  = width;
        proof.memo_height = height;
        proof.memo_valid  = true;
    }
    return proof.memo_covers;
}

bool MetalRender::Impl::passDraws(std::size_t index) const
{
    const auto& pass = prepared[index];
    if (!descriptions[index].enabled || pass.kind != MetalPassKind::CustomShader || pass.pipeline == nil) return false;
    if (pass.unproduced_input) return false;
    if (index < noop_draws.size() && noop_draws[index] != 0) return false;
    const auto& desc = descriptions[index];
    return desc.visibility_node == nullptr || desc.visibility_node->EffectiveVisible() ||
           (desc.visibility_node->MustProduce() && ! desc.target_key.empty() &&
            desc.target_key != wallpaper::SpecTex_Default);
}

void MetalRender::Impl::prepareNoopProof(const ScenePassDescription& desc, PreparedPass& out) const
{
    auto& proof = out.noop;
    proof       = {};
    // Nothing but the colour may reach the target: no depth written, one sample, no resolve of
    // the scene's depth that the render pass would otherwise carry out.
    if (desc.kind != MetalPassKind::CustomShader || desc.depth_only || desc.depth_write ||
        desc.samples != 1 || desc.scene_depth_attachment) {
        return;
    }
    if (! BlendKeepsDestinationAtZeroAlpha(ToMetalBlendState(desc.blend, desc.alpha_rule, 1))) return;
    const auto& reflection = out.reflection;
    // The members are looked up in the one block the passes bind.
    if (reflection.blocks.size() > 1) return;
    const auto* block = reflection.uniformBlock();
    for (std::size_t channel = 0; channel < 4; ++channel) {
        const auto& factors = reflection.fragment_colour[channel];
        if (! factors.has_value() || factors->empty()) return;
        for (const auto& factor : *factors) {
            if (factor.member.empty()) {
                proof.channels[channel].push_back({ .offset = -1, .constant = factor.constant });
                continue;
            }
            const auto* member = reflection.member(factor.member);
            if (block == nullptr || member == nullptr || member->array_count != 0 ||
                factor.component >= member->element_count ||
                uint64_t(member->offset) + 4u * (uint64_t(factor.component) + 1u) > block->size) {
                proof = {};
                return;
            }
            proof.channels[channel].push_back(
                { .offset = static_cast<int32_t>(member->offset + 4u * factor.component) });
        }
    }
    proof.candidate = true;
}

bool MetalRender::Impl::passLeavesTargetAsIs(std::size_t index, const uint8_t* uniform_base) const
{
    const auto& pass  = prepared[index];
    const auto& proof = pass.noop;
    if (! proof.candidate || ! passDraws(index)) return false;
    // The variant program reads its own uniforms.
    if (index < video_plane_active.size() && video_plane_active[index] != 0) return false;
    id<MTLTexture> target = index < pass_targets.size() ? pass_targets[index] : nil;
    if (target == nil || target.sampleCount != 1 || ! BlendKeepsTexelsExactly(target.pixelFormat)) return false;
    // The bytes the GPU reads for this draw: written before the plan, never after it.
    const uint8_t* uniforms = uniform_base != nullptr ? uniform_base + pass.uniform_offset : nullptr;
    bool zero_alpha = false;
    for (std::size_t channel = 0; channel < 4; ++channel) {
        // Finite factors whose magnitudes multiply to well within a float's range: the product
        // is finite in whatever order the shader multiplies, and zero when a factor is.
        double bound = 1.0;
        for (const auto& factor : proof.channels[channel]) {
            float value = factor.constant;
            if (factor.offset >= 0) {
                if (uniforms == nullptr || uint32_t(factor.offset) + sizeof(float) > pass.uniform_size) return false;
                std::memcpy(&value, uniforms + factor.offset, sizeof(value));
            }
            if (! std::isfinite(value)) return false;
            bound *= std::max(1.0, std::fabs(double(value)));
            if (channel == 3 && value == 0.0f) zero_alpha = true;
        }
        if (! (bound < 1e30)) return false;
    }
    return zero_alpha;
}

void MetalRender::Impl::markNoopDraws(const uint8_t* uniform_base)
{
    if (noop_candidates.empty() || ! NoopDrawSkipSwitch().load(std::memory_order_relaxed)) return;
    for (const auto index : noop_candidates) {
        if (index < noop_draws.size() && passLeavesTargetAsIs(index, uniform_base)) noop_draws[index] = 1;
    }
}

void MetalRender::Impl::planHiddenWork(const Scene& scene)
{
    hidden_clear_at.assign(descriptions.size(), -1);
    hidden_clears.clear();
    hidden_copy_at.assign(descriptions.size(), -1);
    hidden_copies.clear();
    if (! HiddenLayerWorkSwitch().load(std::memory_order_relaxed)) return;
    // A sorted scene orders its passes anew as it runs; it keeps its clears.
    if (! sorted_draws.empty()) return;
    // Names whose image another name may hold, trade or pin, that a copy writes whole whatever
    // is visible, that carry depth or samples, or that anything outside the pass list reads:
    // left alone.
    std::unordered_set<std::string> excluded { scene_output_key };
    excluded.insert(pinned_target_keys.begin(), pinned_target_keys.end());
    for (const auto& [alias, key] : target_aliases) {
        excluded.insert(alias);
        excluded.insert(key);
    }
    for (const auto& swap : feedback_swaps) {
        if (! swap.valid) continue;
        excluded.insert(swap.source_key);
        excluded.insert(swap.copy_key);
    }
    for (const auto& group : pooled_trades) {
        excluded.insert(group.source_key);
        for (const auto& copy : group.copies) excluded.insert(copy.key);
    }
    for (const auto* table : { &ms_targets, &depth_targets, &ms_depth_targets }) {
        for (const auto& [key, texture] : *table) {
            (void)texture;
            excluded.insert(key);
        }
    }
    for (const auto& desc : descriptions) {
        if (desc.enabled && desc.kind == MetalPassKind::Copy) excluded.insert(desc.target_key);
    }
    const auto considered = [&](std::size_t i) {
        const auto& desc = descriptions[i];
        if (excluded.contains(desc.target_key)) return false;
        if (desc.samples != 1 || desc.generate_mipmaps || desc.scene_depth_attachment) return false;
        if (i < pass_depths.size() && pass_depths[i] != nil) return false;
        id<MTLTexture> target = i < pass_targets.size() ? pass_targets[i] : nil;
        return target != nil && target.mipmapLevelCount == 1 && target.sampleCount == 1;
    };
    const auto produced = [this](std::size_t j) { return j >= prepared.size() || ! prepared[j].unproduced_input; };
    auto plan = PlanUnreadClears(descriptions, execution_order, considered, produced);
    for (std::size_t i = 0; i < plan.size(); ++i) {
        if (! plan[i].has_value()) continue;
        hidden_clear_at[i] = static_cast<int32_t>(hidden_clears.size());
        hidden_clears.push_back({ std::move(*plan[i]) });
    }

    // A copy made as a copy: not removed by the copy plan, not traded after its source's last
    // reader, not one of a pooled set. Its destination is no other trade's name, not pinned,
    // aliased, multisampled or mip-mapped, not the scene output, and not a name a new graph
    // takes over with its pixels (a layer composite, a layer link read before it is filled).
    const auto copy_considered = [&](std::size_t i) {
        const auto& desc = descriptions[i];
        if (i < copy_elision.size() && copy_elision[i] != render::CopyElision::None) return false;
        if (i < feedback_swaps.size() && feedback_swaps[i].valid && feedback_swaps[i].deferred) return false;
        if (desc.generate_mipmaps) return false;
        const auto& key = desc.target_key;
        if (key == scene_output_key || pinned_target_keys.contains(key) || target_aliases.contains(key) ||
            std::any_of(target_aliases.begin(), target_aliases.end(), [&key](const auto& a) { return a.second == key; }) ||
            ms_targets.contains(key) || depth_targets.contains(key) ||
            std::string_view(key).starts_with(WE_IMAGE_LAYER_COMPOSITE_PREFIX)) {
            return false;
        }
        if (const auto* target = scene.FindRenderTarget(key); target == nullptr || target->carriesPreviousFrame) return false;
        for (std::size_t k = 0; k < feedback_swaps.size(); ++k) {
            const auto& swap = feedback_swaps[k];
            if (swap.valid && k != i && (swap.source_key == key || swap.copy_key == key)) return false;
        }
        // A pooled copy's own name is its own: one left out takes no image from the set and
        // gives none back (`pooled_skipped`).
        for (const auto& group : pooled_trades) {
            if (group.source_key == key) return false;
            for (const auto& copy : group.copies)
                if (copy.key == key && copy.index != i) return false;
        }
        id<MTLTexture> target = i < pass_targets.size() ? pass_targets[i] : nil;
        return target != nil && target.mipmapLevelCount == 1 && target.sampleCount == 1;
    };
    auto copies = PlanUnreadCopies(descriptions, execution_order, copy_considered);
    for (std::size_t i = 0; i < copies.size(); ++i) {
        if (! copies[i].has_value()) continue;
        hidden_copy_at[i] = static_cast<int32_t>(hidden_copies.size());
        hidden_copies.push_back({ std::move(*copies[i]) });
    }
}

bool MetalRender::Impl::hiddenClearUnread(std::size_t index) const
{
    if (index >= hidden_clear_at.size() || hidden_clear_at[index] < 0) return false;
    for (const auto reader : hidden_clears[static_cast<std::size_t>(hidden_clear_at[index])].readers) {
        if (reader < static_skip.size() && static_skip[reader] != 0) continue;
        if (passDraws(reader)) return false;
    }
    return true;
}

bool MetalRender::Impl::hiddenCopyUnread(std::size_t index) const
{
    if (index >= hidden_copy_at.size() || hidden_copy_at[index] < 0) return false;
    for (const auto reader : hidden_copies[static_cast<std::size_t>(hidden_copy_at[index])].readers) {
        if (reader < static_skip.size() && static_skip[reader] != 0) continue;
        if (passDraws(reader)) return false;
    }
    return true;
}

void MetalRender::Impl::settleHiddenClears(id<MTLCommandBuffer> command)
{
    if (hidden_stale.empty()) return;
    for (const auto& [texture, color] : hidden_stale) {
        if (command == nil || texture == nil) continue;
        MTLRenderPassDescriptor* descriptor = [MTLRenderPassDescriptor renderPassDescriptor];
        AttachForClear(descriptor, texture, color);
        id<MTLRenderCommandEncoder> encoder = [command renderCommandEncoderWithDescriptor:descriptor];
        if (encoder == nil) continue;
        if (GpuLabelsEnabled()) encoder.label = GpuLabel("settle left-out clear");
        [encoder endEncoding];
    }
    hidden_stale.clear();
    hidden_stale_at_frame_start.clear();
}

bool MetalRender::Impl::ensureSceneCopyPipeline(MTLPixelFormat format)
{
    if (scene_copy_pipelines.contains(static_cast<uint32_t>(format))) return true;
    if (present_library == nil) return false;
    MTLRenderPipelineDescriptor* descriptor = [MTLRenderPipelineDescriptor new];
    descriptor.vertexFunction   = [present_library newFunctionWithName:@"owe_present_vertex"];
    descriptor.fragmentFunction = [present_library newFunctionWithName:@"owe_copy_fragment"];
    descriptor.colorAttachments[0].pixelFormat = format;
    NSError* error = nil;
    id<MTLRenderPipelineState> pipeline =
        [device newRenderPipelineStateWithDescriptor:descriptor error:&error];
    if (pipeline == nil) {
        // Not a failed scene: the copies are simply made as copies.
        LOG_ERROR("metal render: the scene copy pipeline failed to build: %s",
                  error != nil ? error.localizedDescription.UTF8String : "unknown error");
        return false;
    }
    scene_copy_pipelines.emplace(static_cast<uint32_t>(format), pipeline);
    return true;
}

void MetalRender::Impl::shareTargetImages(Scene& scene)
{
    if (! TargetSharingSwitch().load()) return;

    // The span of passes each target is touched in, and whether it can give
    // its image up outside that span. A target qualifies only if nothing
    // before or after the span in a frame expects its pixels: its first touch
    // in a frame is a clear that really happens (a clear step, or a draw that
    // opens with a clear and is not dropped for an input nothing produces),
    // nothing copies into or out of it (which keeps copy elision and texture
    // trades to their own images), and it is not carried into the next frame,
    // pinned by the reuse table, mip-mapped, depth-attached or the output the
    // composition and the posters read.
    struct Span
    {
        std::size_t first { 0 };
        std::size_t last { 0 };
        bool        seen { false };
        bool        shareable { true };
    };
    std::unordered_map<std::string, Span> spans;
    const auto touch = [&spans](const std::string& key, std::size_t index, bool opens_clean) {
        if (key.empty()) return;
        auto& span = spans[key];
        if (! span.seen) {
            span.seen      = true;
            span.first     = index;
            span.shareable = opens_clean;
        }
        span.last = index;
    };
    for (std::size_t i = 0; i < descriptions.size(); ++i) {
        const auto& desc = descriptions[i];
        switch (desc.kind) {
        case MetalPassKind::Copy:
            for (const auto* key : { &desc.source_key, &desc.target_key }) {
                touch(*key, i, false);
                if (! key->empty()) spans[*key].shareable = false;
            }
            break;
        case MetalPassKind::Clear: touch(desc.target_key, i, true); break;
        case MetalPassKind::CustomShader: {
            // Reads come first: a draw samples before it writes.
            for (const auto& key : desc.texture_keys) touch(key, i, false);
            const bool clears = desc.load_action == MetalLoadAction::Clear &&
                                (i >= prepared.size() || ! prepared[i].unproduced_input);
            touch(desc.target_key, i, clears);
            break;
        }
        case MetalPassKind::Virtual:
        case MetalPassKind::Unsupported: break;
        }
    }

    const auto output = scene.ResolveRenderTargetName(SpecTex_Default);
    struct Candidate
    {
        std::string key;
        Span        span;
    };
    std::vector<Candidate> candidates;
    for (const auto& [key, span] : spans) {
        if (! span.shareable || key == output) continue;
        if (!execution_order.empty()) {
            SceneNode* owner = nullptr;
            for (const auto& desc : descriptions) {
                if (desc.target_key == key) { owner = desc.sort_owner; break; }
            }
            if (!ownerLocalTarget(key, owner)) continue;
        }
        if (owned_targets.count(key) == 0 || target_aliases.count(key) != 0) continue;
        if (pinned_target_keys.count(key) != 0 || depth_targets.count(key) != 0 ||
            ms_depth_targets.count(key) != 0) continue;
        const auto texture = targets.find(key);
        if (texture == targets.end() || texture->second == nil ||
            texture->second.mipmapLevelCount != 1) {
            continue;
        }
        const auto* target = scene.FindRenderTarget(key);
        if (target == nullptr || target->carriesPreviousFrame ||
            std::string_view(key).starts_with(WE_IMAGE_LAYER_COMPOSITE_PREFIX)) {
            continue;
        }
        candidates.push_back({ key, span });
    }
    // Earliest first, so each target takes the first image of its shape that
    // is free by then: the interval colouring that uses fewest images.
    std::sort(candidates.begin(), candidates.end(), [](const Candidate& a, const Candidate& b) {
        return a.span.first != b.span.first ? a.span.first < b.span.first : a.key < b.key;
    });
    struct Image
    {
        id<MTLTexture> texture { nil };
        std::size_t    free_after { 0 };
    };
    std::vector<Image> images;
    for (const auto& candidate : candidates) {
        id<MTLTexture> own = targets.at(candidate.key);
        Image*         reuse = nullptr;
        for (auto& image : images) {
            if (image.free_after >= candidate.span.first) continue;
            if (image.texture.width != own.width || image.texture.height != own.height ||
                image.texture.pixelFormat != own.pixelFormat || image.texture.usage != own.usage) {
                continue;
            }
            reuse = &image;
            break;
        }
        if (reuse == nullptr) {
            images.push_back({ own, candidate.span.last });
            continue;
        }
        // The target's own image is released with this assignment; the one it
        // takes over was cleared at compile like every other and is cleared
        // again by this target's first draw each frame.
        targets[candidate.key] = reuse->texture;
        reuse->free_after      = candidate.span.last;
    }
}

void MetalRender::Impl::planPooledTrades(Scene& scene)
{
    pooled_trades.clear();
    pooled_copy_at.assign(descriptions.size(), { -1, -1 });
    pooled_release_at.assign(descriptions.size() + 1, {});
    if (! TargetSharingSwitch().load()) return;

    // Every traded copy, grouped by the source it copies.
    std::map<std::string, std::vector<std::size_t>> by_source;
    for (std::size_t i = 0; i < feedback_swaps.size(); ++i) {
        if (feedback_swaps[i].valid && ! feedback_swaps[i].deferred)
            by_source[feedback_swaps[i].source_key].push_back(i);
    }
    const auto reads = [](const ScenePassDescription& desc, const std::string& key) {
        if (desc.kind == MetalPassKind::Copy) return desc.source_key == key;
        return std::find(desc.texture_keys.begin(), desc.texture_keys.end(), key) !=
               desc.texture_keys.end();
    };

    for (auto& [source, copies] : by_source) {
        const auto source_found = targets.find(source);
        if (source_found == targets.end() || source_found->second == nil) continue;
        // Each copy has to be the only writer of its name, be read only by
        // later draws, and hold nothing a later frame reads. Otherwise the
        // source keeps its ordinary trades.
        std::vector<std::pair<std::size_t, std::size_t>> spans; // copy index, last reader
        bool qualifies = true;
        for (const auto i : copies) {
            const auto& key = feedback_swaps[i].copy_key;
            const auto* target = scene.FindRenderTarget(key);
            if (target == nullptr || target->carriesPreviousFrame ||
                feedback_swaps[i].copy_passes != std::vector<std::size_t> { i } ||
                pinned_target_keys.count(key) != 0) {
                qualifies = false;
                break;
            }
            std::size_t last = rankOf(i);
            for (std::size_t j = 0; j < descriptions.size() && qualifies; ++j) {
                if (j == i || ! reads(descriptions[j], key)) continue;
                if (rankOf(j) < rankOf(i) || descriptions[j].kind != MetalPassKind::CustomShader) qualifies = false;
                last = std::max(last, rankOf(j));
            }
            if (! qualifies) break;
            spans.emplace_back(i, last);
        }
        if (! qualifies) continue;

        // The most copies alive at once, simulated in pass order: a copy takes
        // an image when it runs and gives one back after its last reader.
        std::size_t live = 0, most = 0;
        for (std::size_t j = 0; j < descriptions.size(); ++j) {
            for (const auto& [copy, last] : spans) {
                if (last + 1 == j) --live;
            }
            for (const auto& [copy, last] : spans) {
                if (rankOf(copy) == j) most = std::max(most, ++live);
            }
        }

        PooledTrade group;
        group.source_key    = source;
        group.source_slot   = &source_found->second;
        group.source_passes = feedback_swaps[copies.front()].source_passes;
        group.images.push_back(source_found->second);
        const int index = static_cast<int>(pooled_trades.size());
        for (std::size_t k = 0; k < copies.size(); ++k) {
            const auto  i     = copies[k];
            const auto& key   = feedback_swaps[i].copy_key;
            auto        found = targets.find(key);
            // The first `most` copies' own images become the set; the rest are
            // released. Every copy name starts on one of the set's images,
            // which it holds no pixels of until it runs.
            if (group.images.size() < most + 1) group.images.push_back(found->second);
            found->second = group.images.back();
            owned_targets.erase(key);
            group.copies.push_back({ i, key, &found->second });
            pooled_copy_at[i] = { index, static_cast<int>(k) };
            pooled_release_at[spans[k].second + 1].emplace_back(index, static_cast<int>(k));
        }
        pooled_trades.push_back(std::move(group));
    }
}

void MetalRender::Impl::refreshTradeOrder()
{
    for (auto& swap : feedback_swaps)
        if (swap.valid && ! swap.deferred)
            swap.prefix = descriptions[swap.reader].load_action == MetalLoadAction::Load;
    for (auto& releases : pooled_release_at) releases.clear();
    for (std::size_t g = 0; g < pooled_trades.size(); ++g) {
        const auto& group = pooled_trades[g];
        for (std::size_t k = 0; k < group.copies.size(); ++k) {
            const auto& copy = group.copies[k];
            auto last = rankOf(copy.index);
            for (std::size_t i = 0; i < descriptions.size(); ++i) {
                const auto& desc = descriptions[i];
                if (std::find(desc.texture_keys.begin(), desc.texture_keys.end(), copy.key) != desc.texture_keys.end())
                    last = std::max(last, rankOf(i));
            }
            pooled_release_at[last + 1].emplace_back(static_cast<int>(g), static_cast<int>(k));
        }
    }
}

void MetalRender::Impl::releasePooledTrades()
{
    for (auto& group : pooled_trades) {
        for (auto& copy : group.copies) {
            // Removed from the names this renderer owns when it was pooled, so
            // the reallocation that follows gives it a fresh, cleared image.
            targets.erase(copy.key);
        }
    }
    pooled_trades.clear();
}

void MetalRender::Impl::beginPooledTrades()
{
    pooled_snapshot.clear();
    pooled_moves = 0;
    for (auto& group : pooled_trades) {
        pooled_snapshot.emplace_back(group.source_slot, *group.source_slot);
        group.free.clear();
        for (id<MTLTexture> image : group.images) {
            if (image != *group.source_slot) group.free.push_back(image);
        }
        for (auto& copy : group.copies) pooled_snapshot.emplace_back(copy.slot, *copy.slot);
    }
}

void MetalRender::Impl::abandonPooledTrades(Scene& scene)
{
    for (auto& [slot, texture] : pooled_snapshot) *slot = texture;
    pooled_snapshot.clear();
    if (! pooled_trades.empty()) refreshPassTargets(scene);
}

namespace {

bool FormatSupportsFramebufferFetch(MTLPixelFormat format)
{
    switch (format) {
    case MTLPixelFormatRGBA8Unorm:
    case MTLPixelFormatBGRA8Unorm:
    case MTLPixelFormatRGBA16Float: return true;
    default: return false;
    }
}

MTLRenderPassDescriptor* AcquireRenderPassDescriptor(bool reuse_color_descriptor,
                                                     MTLRenderPassDescriptor* __strong* color_descriptor,
                                                     const ScenePassDescription& desc,
                                                     id<MTLTexture> depth)
{
    const bool single_color = !desc.depth_only && desc.samples == 1;
    if (!reuse_color_descriptor || !single_color) return [MTLRenderPassDescriptor renderPassDescriptor];
    if (depth != nil) return [MTLRenderPassDescriptor renderPassDescriptor];
    if (*color_descriptor == nil) *color_descriptor = [MTLRenderPassDescriptor renderPassDescriptor];
    return *color_descriptor;
}

} // namespace

bool MetalRender::Impl::snapshotBindingsAllowFetch(std::size_t copy_index, std::size_t reader) const
{
    const auto& copy = descriptions[copy_index];
    const auto& draw = descriptions[reader];
    const auto& pass = prepared[reader];
    if (!copy.draw_snapshot || !copy.enabled) return false;
    if (copy.generate_mipmaps || !draw.enabled) return false;
    if (!sorted_draws.empty() || draw.load_action != MetalLoadAction::Load) return false;
    if (draw.samples != 1 || draw.depth_only) return false;
    if (pass.dynamic_mesh || pass.program == nullptr) return false;
    if (pass.program->hasVideoPlaneCandidate()) return false;
    const int slot = pass.reflection.framebuffer_slot;
    if (slot < 0 || pass.reflection.framebuffer_fragment.empty()) return false;
    const auto slot_index = static_cast<std::size_t>(slot);
    if (slot_index >= pass.texture_slots.size() || slot_index >= draw.texture_keys.size()) return false;
    if (draw.texture_keys[slot_index] != copy.target_key) return false;
    const auto& binding = pass.texture_slots[slot_index];
    if (binding.vertex_texture >= 0 || binding.vertex_sampler >= 0) return false;
    if (binding.fragment_texture < 0) return false;
    if (slot_index < draw.cover_keys.size() && !draw.cover_keys[slot_index].empty()) return false;
    return (draw.light_cookie_slots & (1u << slot)) == 0;
}

bool MetalRender::Impl::snapshotGeometryAllowsFetch(const Scene& scene, std::size_t copy_index, std::size_t reader) const
{
    const auto& copy = descriptions[copy_index];
    const auto& draw = descriptions[reader];
    const auto& pass = prepared[reader];
    const auto slot_index = static_cast<std::size_t>(pass.reflection.framebuffer_slot);
    if (pass.reflection.framebuffer_extent || pass.reflection.framebuffer_projected) {
        const auto* spec = scene.FindRenderTarget(copy.target_key);
        // Interpolating a projected UV can move a linear sample a fraction of a
        // texel. Even on UNORM8 a threshold in the fragment can amplify that to 255.
        if (!spec || !FramebufferPointSampler(spec->sample)) return false;
        if (pass.texture_slots[slot_index].comparison) return false;
    }
    if (const auto& extent = pass.reflection.framebuffer_extent) {
        const auto target = pass_targets[reader];
        if (target.width != (*extent)[0] || target.height != (*extent)[1]) return false;
    }
    // Match the encoder's choice of indexed triangles or a non-indexed strip.
    auto count = pass.vertex_count;
    if (pass.index_buffer != nil && pass.index_count > 0) {
        if (pass.draw_ranges.size() > 1) return false;
        count = pass.draw_ranges.empty() ? pass.index_count : pass.draw_ranges.front().indexCount;
    }
    if (count != 3 && !pass.fetch_quad) return false;
    if (!pass.reflection.framebuffer_projected) return true;
    if (!pass.fetch_quad || draw.viewport != std::array<float, 4>{0, 0, 1, 1}) return false;
    return draw.target_width == pass_targets[reader].width && draw.target_height == pass_targets[reader].height;
}

bool MetalRender::Impl::snapshotIsPrivateToReader(std::size_t copy_index, std::size_t reader, std::size_t slot) const
{
    const auto& key = descriptions[copy_index].target_key;
    for (std::size_t j = 0; j < descriptions.size(); ++j) {
        const auto& other = descriptions[j];
        if (j != copy_index && other.target_key == key) return false;
        if (other.source_key == key) return false;
        for (std::size_t k = 0; k < other.texture_keys.size(); ++k) {
            if (other.texture_keys[k] != key) continue;
            if (j != reader || k != slot) return false;
        }
    }
    return true;
}

// The reader must shade each covered sample at most once, or it might read a pixel
// an earlier primitive of its own draw replaced.
bool MetalRender::Impl::prepareFramebufferFetch(const Scene& scene, std::size_t copy_index, std::size_t reader)
{
    if (!snapshotBindingsAllowFetch(copy_index, reader) || !snapshotGeometryAllowsFetch(scene, copy_index, reader))
        return false;
    const auto slot_index = static_cast<std::size_t>(prepared[reader].reflection.framebuffer_slot);
    if (!snapshotIsPrivateToReader(copy_index, reader, slot_index)) return false;
    if (![device supportsFamily:MTLGPUFamilyApple1]) return false;
    const auto format = pass_targets[reader].pixelFormat;
    if (!FormatSupportsFramebufferFetch(format)) return false;

    const auto& draw = descriptions[reader];
    auto& pass = prepared[reader];
    auto stages = pass.program->stages;
    for (auto& stage : stages)
        if (stage.kind == SceneMetalStageKind::Fragment) stage.source = pass.reflection.framebuffer_fragment;
    MetalPipelineKey key {
        .program_id = ProgramContentId(stages),
        .vertex_layout_id = pass.vertex_layout_id,
        .blend = ToMetalBlendState(draw.blend, draw.alpha_rule, 1),
        .color_format = static_cast<MetalPixelFormat>(format),
        .depth_format = pass_depths[reader] == nil ? MetalPixelFormat::Invalid : MetalPixelFormat::Depth32Float,
        .depth_compare = draw.depth_test ? draw.depth_compare : MetalDepthCompare::Never,
        .sample_count = 1, .write_alpha = draw.write_alpha, .depth_test = draw.depth_test, .depth_write = draw.depth_write,
    };
    std::string error;
    pass.fetch_pipeline = MetalProgramCache::shared().pipelineFor(device, key, stages, pass.vertex_descriptor,
                                                                  pipeline_archive_root, &error);
    return pass.fetch_pipeline != nil;
}

void MetalRender::Impl::tryAttachFramebufferFetch(const Scene& scene, std::size_t copy,
                                                  std::size_t reader, bool eligible)
{
    if (eligible && prepareFramebufferFetch(scene, copy, reader)) prepared[copy].fetch_reader = reader;
}

void MetalRender::Impl::markEmptyDynamicDrawNoop(std::size_t index, bool skip_empty_draws)
{
    if (!skip_empty_draws) return;
    const auto& pass = prepared[index];
    if (pass.index_count != 0 || pass.vertex_count != 0) return;
    if (CanSkipEmptyDraw(descriptions[index], pass_depths[index] != nil)) noop_draws[index] = 1;
}

bool MetalRender::Impl::activateFramebufferFetch(std::size_t copy_index, id<MTLTexture> target,
                                                 const uint8_t* uniform_base)
{
    const auto& pass = prepared[copy_index];
    if (!pass.fetch_reader) return false;
    auto& reader = prepared[*pass.fetch_reader];
    reader.fetch_active = true;
    if (reader.fetch_quad) {
        const auto& proof = reader.overwrite;
        std::array<float, 16> matrix { 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 };
        if (proof.matrix_offset >= 0) {
            reader.fetch_active = uniform_base != nullptr;
            if (uniform_base)
                std::memcpy(matrix.data(), uniform_base + reader.uniform_offset + proof.matrix_offset,
                            sizeof(matrix));
        }
        reader.fetch_active = reader.fetch_active &&
            QuadKeepsScreenCoordinates(proof.quad, matrix, target.width, target.height);
    }
    if (!reader.fetch_active) return false;
    if (copy_index < pooled_copy_at.size() && pooled_copy_at[copy_index].first >= 0)
        pooled_skipped.push_back(pooled_copy_at[copy_index]);
    return true;
}

void MetalRender::Impl::planFeedbackSwaps(const Scene& scene)
{
    for (auto& pass : prepared) {
        pass.fetch_pipeline = nil;
        pass.fetch_reader.reset();
        pass.fetch_active = false;
    }
    const bool tile_reads = ProgrammableBlendingSwitch().load(std::memory_order_relaxed);
    const char* pin_override = std::getenv("WALLPAPER_MACHINE_FEEDBACK_PIN_CHECK");
    const bool use_pins = pin_override == nullptr || std::string_view(pin_override) != "0";
    feedback_swaps.assign(descriptions.size(), FeedbackSwap {});
    frame_swaps.clear();
    opening_copies.clear();
    // Part of the copy plan, and switched with it: with scene optimisation off,
    // every copy the graph asks for is made as a copy.
    if (! render::SceneOptimizationEnabled() || FeedbackCopiesForcedByEnvironment()) {
        return;
    }

    // A texture another name shares -- through an elided copy -- would carry
    // that name along with the trade.
    std::unordered_map<const void*, uint32_t> names_per_texture;
    for (const auto& [key, texture] : targets) {
        (void)key;
        if (texture != nil) ++names_per_texture[(__bridge const void*)texture];
    }
    const auto exclusive = [&](const std::string& key) -> id<MTLTexture> {
        const auto found = targets.find(key);
        if (found == targets.end() || found->second == nil) return nil;
        return names_per_texture[(__bridge const void*)found->second] == 1 ? found->second : nil;
    };
    const auto reads = [](const ScenePassDescription& desc, const std::string& key) {
        if (desc.kind == MetalPassKind::Copy) return desc.source_key == key;
        return std::find(desc.texture_keys.begin(), desc.texture_keys.end(), key) !=
               desc.texture_keys.end();
    };
    const auto uses_depth = [this](const std::vector<std::size_t>& passes) {
        return std::any_of(passes.begin(), passes.end(), [this](std::size_t k) {
            return k < pass_depths.size() && pass_depths[k] != nil;
        });
    };

    for (std::size_t i = 0; i < descriptions.size(); ++i) {
        const auto& copy = descriptions[i];
        if (copy.kind != MetalPassKind::Copy || copy.source_key == copy.target_key) continue;
        if (i < copy_elision.size() && copy_elision[i] != render::CopyElision::None) continue;
        id<MTLTexture> source      = exclusive(copy.source_key);
        id<MTLTexture> destination = exclusive(copy.target_key);
        if (source == nil || destination == nil) continue;
        if (source.width != destination.width || source.height != destination.height ||
            source.pixelFormat != destination.pixelFormat || source.mipmapLevelCount != 1 ||
            destination.mipmapLevelCount != 1) {
            continue;
        }
        if (! ensureSceneCopyPipeline(destination.pixelFormat)) continue;

        // The next pass to touch the source has to be the one that draws into
        // it without reading it, and nothing before it may write the copy.
        if (!ownerLocalTarget(copy.target_key, copy.sort_owner)) continue;
        std::size_t reader = descriptions.size();
        for (std::size_t position = rankOf(i) + 1; position < descriptions.size(); ++position) {
            const auto j = passAt(position);
            const auto& next = descriptions[j];
            if (next.target_key == copy.target_key) break;
            const bool writes = next.target_key == copy.source_key;
            const bool read   = reads(next, copy.source_key);
            if (! writes && ! read) continue;
            if (writes && ! read) reader = j;
            break;
        }
        if (reader == descriptions.size()) continue;
        const auto& draw = descriptions[reader];
        if (!sorted_draws.empty() && draw.sort_owner != copy.sort_owner) continue;
        if (draw.kind != MetalPassKind::CustomShader ||
            draw.load_action == MetalLoadAction::DontCare) {
            continue;
        }
        // An image the reuse table keeps across frames keeps its texture too.
        // A delayed input can need the signature of an unpinned target. Its pixels are
        // still redrawn each frame and its exclusive texture can safely change names.
        const bool pinned = pinned_target_keys.contains(copy.source_key) || pinned_target_keys.contains(copy.target_key);
        if (reader < pass_reads_own_target.size() && pass_reads_own_target[reader] != 0) continue;
        tryAttachFramebufferFetch(scene, i, reader, !pinned && tile_reads);
        if (use_pins ? pinned : static_cache.PassSampled(i) || static_cache.PassSampled(reader)) continue;

        FeedbackSwap swap;
        for (std::size_t k = 0; k < descriptions.size(); ++k) {
            if (descriptions[k].target_key == copy.source_key) swap.source_passes.push_back(k);
            if (descriptions[k].target_key == copy.target_key) swap.copy_passes.push_back(k);
        }
        // The copy that opens the reader's render pass is built for a colour
        // attachment alone.
        if (uses_depth(swap.source_passes) || uses_depth(swap.copy_passes)) continue;
        swap.valid        = true;
        swap.reader       = reader;
        swap.prefix       = draw.load_action == MetalLoadAction::Load;
        swap.source_key   = copy.source_key;
        swap.copy_key     = copy.target_key;
        feedback_swaps[i] = std::move(swap);
    }
}

bool MetalRender::Impl::feedbackReaderRenders(std::size_t index) const
{
    const auto reader = feedback_swaps[index].reader;
    if (reader < static_skip.size() && static_skip[reader] != 0) return false;
    return passDraws(reader) || passClears(reader);
}

bool MetalRender::Impl::passClears(std::size_t index) const
{
    if (!descriptions[index].enabled || descriptions[index].load_action != MetalLoadAction::Clear) return false;
    return index >= prepared.size() || ! prepared[index].unproduced_input;
}

void MetalRender::Impl::tradeFeedbackTextures(std::size_t index)
{
    const auto& swap   = feedback_swaps[index];
    const auto  source = targets.find(swap.source_key);
    const auto  copy   = targets.find(swap.copy_key);
    if (source == targets.end() || copy == targets.end()) return;
    std::swap(source->second, copy->second);
    for (const auto k : swap.source_passes) pass_targets[k] = source->second;
    for (const auto k : swap.copy_passes) pass_targets[k] = copy->second;
    if (swap.source_key == scene_output_key) scene_output_target = source->second;
    if (swap.copy_key == scene_output_key) scene_output_target = copy->second;
    // A pooled source's set of images follows its name: the image it gave up
    // leaves the set and the one it took joins it, so the next frame's free
    // images are never one another name holds.
    for (auto& group : pooled_trades) {
        if (group.source_key != swap.source_key && group.source_key != swap.copy_key) continue;
        for (auto& image : group.images) {
            if (image == source->second) image = copy->second;
            else if (image == copy->second) image = source->second;
        }
    }
}

/// A copy the feedback trades cannot take, because passes after it read the source before
/// anything writes it again: a motion blur's history copy (accumulate into one buffer, copy it
/// to the history, combine from the buffer) or the bloom and colour-option results copied back
/// into the scene's image. Leaving the copy out and trading the two names' textures after the
/// source's last reader gives every later reader of either name the pixels it reads now: the
/// copy's name holds the source's image, untouched since the copy, and the source's name a
/// stale image that its next writer replaces before anything reads it.
///
/// Planned only where that holds in every frame. Both textures private to their one name, of
/// one shape, format and usage, one sample and one mip level, neither a depth image nor pinned
/// by the reuse table; the source single-sampled and in no pooled trade, the copy's name at most
/// a pooled trade's source (whose image set then follows the trade); a sorted scene not at all,
/// because its order changes from frame to frame. Between the copy and the trade nothing
/// touches the copy's name and no other copy reads the source. The source's next writer is a
/// draw or clear of it alone that the reuse table never skips. Later in the frame, it renders
/// in the frame the trade is made, or the copy is made as a copy; one that loads opens with the
/// copy as a traded feedback reader does, and nothing writes the copy's name before it.
/// Otherwise it is the next frame's first pass on the source, and the source is not the scene's
/// output, which the composition reads after the frame. Unless that pass always clears, it may
/// leave the source as it is (a hidden layer, a load nothing proves it overwrites): the source
/// is then copied back from the copy's name before it, which only this copy writes and no other
/// trade moves.
void MetalRender::Impl::planCopyTrades(Scene& scene)
{
    pending_copy_trades.clear();
    copy_restores.clear();
    if (! CopyTradesSwitch().load(std::memory_order_relaxed) || ! render::SceneOptimizationEnabled()) return;
    if (! sorted_draws.empty() || feedback_swaps.size() != descriptions.size()) return;

    std::unordered_map<const void*, uint32_t> names_per_texture;
    for (const auto& [key, texture] : targets) {
        (void)key;
        if (texture != nil) ++names_per_texture[(__bridge const void*)texture];
    }
    std::unordered_set<const void*> depth_images;
    for (const auto* table : { &depth_targets, &ms_depth_targets }) {
        for (const auto& [key, texture] : *table) {
            (void)key;
            if (texture != nil) depth_images.insert((__bridge const void*)texture);
        }
    }
    const auto exclusive = [&](const std::string& key) -> id<MTLTexture> {
        const auto found = targets.find(key);
        if (found == targets.end() || found->second == nil) return nil;
        const auto* image = (__bridge const void*)found->second;
        return names_per_texture[image] == 1 && ! depth_images.contains(image) ? found->second : nil;
    };
    // A pooled source may take the copy's place (its image set follows the trade), not the
    // source's; a pooled copy's image changes every frame.
    std::unordered_set<std::string> pooled, pooled_sources;
    for (const auto& group : pooled_trades) {
        pooled_sources.insert(group.source_key);
        for (const auto& copy : group.copies) pooled.insert(copy.key);
    }
    const auto reads = [](const ScenePassDescription& desc, const std::string& key) {
        if (desc.kind == MetalPassKind::Copy) return desc.source_key == key;
        return std::find(desc.texture_keys.begin(), desc.texture_keys.end(), key) !=
               desc.texture_keys.end();
    };
    // A pass that replaces every texel of its target in every frame without reading it.
    const auto always_clears = [this](std::size_t k) {
        const auto& desc = descriptions[k];
        if (! desc.enabled || desc.conditional_scene_clear || desc.depth_only || desc.samples > 1 ||
            desc.load_action != MetalLoadAction::Clear) {
            return false;
        }
        if (desc.kind == MetalPassKind::Clear) return true;
        return desc.kind == MetalPassKind::CustomShader && (k >= prepared.size() || ! prepared[k].unproduced_input);
    };
    const auto output = scene.ResolveRenderTargetName(SpecTex_Default);

    for (std::size_t i = 0; i < descriptions.size(); ++i) {
        const auto& copy = descriptions[i];
        if (copy.kind != MetalPassKind::Copy || ! copy.enabled || copy.generate_mipmaps ||
            copy.source_key.empty() || copy.source_key == copy.target_key || feedback_swaps[i].valid) {
            continue;
        }
        if (prepared[i].fetch_reader.has_value()) continue;
        if (i < copy_elision.size() && copy_elision[i] != render::CopyElision::None) continue;
        const auto& source_key = copy.source_key;
        const auto& copy_key   = copy.target_key;
        if (pooled.contains(source_key) || pooled_sources.contains(source_key) || pooled.contains(copy_key) ||
            pinned_target_keys.contains(source_key) ||
            pinned_target_keys.contains(copy_key) || target_samples.contains(source_key) ||
            static_cache.PassSampled(i)) {
            continue;
        }
        id<MTLTexture> source      = exclusive(source_key);
        id<MTLTexture> destination = exclusive(copy_key);
        if (source == nil || destination == nil) continue;
        if (source.width != destination.width || source.height != destination.height ||
            source.pixelFormat != destination.pixelFormat || source.usage != destination.usage ||
            source.storageMode != destination.storageMode || source.textureType != MTLTextureType2D ||
            destination.textureType != MTLTextureType2D || source.mipmapLevelCount != 1 ||
            destination.mipmapLevelCount != 1) {
            continue;
        }
        // A layer's composite is handed to a rebuilt graph whatever it carries.
        if (std::string_view(source_key).starts_with(WE_IMAGE_LAYER_COMPOSITE_PREFIX)) continue;

        // The source's readers after the copy, up to its next writer, in the order the passes run.
        std::size_t trade_after  = rankOf(i);
        std::size_t writer       = descriptions.size();
        bool        copy_touched = false;
        bool        copy_written = false;
        bool        refused      = false;
        for (std::size_t position = rankOf(i) + 1; position < descriptions.size() && ! refused; ++position) {
            const auto  j              = passAt(position);
            const auto& next           = descriptions[j];
            const bool  writes_source  = next.target_key == source_key;
            const bool  reads_source   = reads(next, source_key);
            const bool  touches_copy   = next.target_key == copy_key || reads(next, copy_key);
            if (! next.enabled && (writes_source || reads_source || touches_copy)) {
                refused = true;
            } else if (writes_source) {
                refused = reads_source;
                writer  = j;
                break;
            } else if (reads_source) {
                refused     = next.kind == MetalPassKind::Copy || copy_touched || touches_copy;
                trade_after = position;
            }
            if (touches_copy) {
                copy_touched = true;
                copy_written = copy_written || next.target_key == copy_key;
            }
        }
        if (refused) continue;

        FeedbackSwap swap;
        // The source's next writer: a draw or clear of it alone, which the reuse table never skips.
        const auto writes_alone = [&](std::size_t k) {
            const auto& draw = descriptions[k];
            return draw.enabled && ! draw.conditional_scene_clear && ! draw.depth_only && draw.samples <= 1 &&
                   (draw.kind == MetalPassKind::CustomShader || draw.kind == MetalPassKind::Clear) &&
                   ! static_cache.PassSampled(k);
        };
        if (writer < descriptions.size()) {
            if (! writes_alone(writer)) continue;
            const auto& draw = descriptions[writer];
            swap.prefix = draw.load_action == MetalLoadAction::Load;
            if (swap.prefix && (draw.kind != MetalPassKind::CustomShader || copy_written ||
                                (writer < pass_reads_own_target.size() && pass_reads_own_target[writer] != 0) ||
                                ! ensureSceneCopyPipeline(destination.pixelFormat))) {
                continue;
            }
        } else {
            if (source_key == output) continue;
            std::size_t first = i;
            for (std::size_t position = 0; position < rankOf(i); ++position) {
                const auto k = passAt(position);
                if (descriptions[k].target_key == source_key || reads(descriptions[k], source_key)) {
                    first = k;
                    break;
                }
            }
            if (first == i || descriptions[first].target_key != source_key ||
                reads(descriptions[first], source_key) || ! writes_alone(first)) {
                continue;
            }
            writer               = first;
            swap.reader_in_frame = false;
            swap.restores        = ! always_clears(first);
        }
        for (std::size_t k = 0; k < descriptions.size(); ++k) {
            if (descriptions[k].target_key == source_key) swap.source_passes.push_back(k);
            if (descriptions[k].target_key == copy_key) swap.copy_passes.push_back(k);
        }
        // The opening copy is built for a colour attachment alone.
        if (swap.prefix && std::any_of(swap.source_passes.begin(), swap.source_passes.end(), [this](std::size_t k) {
                return k < pass_depths.size() && pass_depths[k] != nil;
            })) {
            continue;
        }
        // A restore reads the copy's name: nothing but this copy may write it.
        if (swap.restores && swap.copy_passes != std::vector<std::size_t> { i }) continue;
        swap.valid        = true;
        swap.deferred     = true;
        swap.reader       = writer;
        swap.trade_after  = trade_after;
        swap.source_key   = source_key;
        swap.copy_key     = copy_key;
        feedback_swaps[i] = std::move(swap);
    }

    // Nor may any other trade move the image a restore reads, or the one an opening copy takes
    // from the copy's name.
    for (std::size_t i = 0; i < feedback_swaps.size(); ++i) {
        auto& swap = feedback_swaps[i];
        if (! swap.valid || ! swap.deferred || ! (swap.restores || swap.prefix)) continue;
        for (std::size_t k = 0; k < feedback_swaps.size() && swap.valid; ++k) {
            const auto& other = feedback_swaps[k];
            if (k != i && other.valid && (other.source_key == swap.copy_key || other.copy_key == swap.copy_key)) {
                swap = FeedbackSwap {};
            }
        }
        if (swap.valid && swap.restores) copy_restores.emplace_back(rankOf(swap.reader), i);
    }
    std::sort(copy_restores.begin(), copy_restores.end());
}

bool MetalRender::Impl::copyTradeWriterReplaces(std::size_t index, const uint8_t* uniform_base)
{
    const auto  writer = feedback_swaps[index].reader;
    const auto& desc   = descriptions[writer];
    if (writer < static_skip.size() && static_skip[writer] != 0) return false;
    if (passClears(writer)) return true;
    if (! passDraws(writer)) return false;
    // A writer that does not load still leaves whatever it does not cover, so only a proven
    // full overwrite replaces the source; otherwise the source is restored first, as the copy
    // would have left it.
    const auto source = targets.find(feedback_swaps[index].source_key);
    return (desc.load_action == MetalLoadAction::Load || desc.load_action == MetalLoadAction::DontCare) &&
           source != targets.end() && passOverwritesTarget(writer, source->second, uniform_base);
}

void MetalRender::Impl::settleCopyTrades(id<MTLCommandBuffer> command)
{
    for (auto& swap : feedback_swaps) {
        if (! swap.valid || ! swap.stale) continue;
        swap.stale        = false;
        const auto source = targets.find(swap.source_key);
        const auto copy   = targets.find(swap.copy_key);
        if (command == nil || source == targets.end() || copy == targets.end()) continue;
        id<MTLBlitCommandEncoder> blit = [command blitCommandEncoder];
        [blit copyFromTexture:copy->second
                  sourceSlice:0
                  sourceLevel:0
                    toTexture:source->second
             destinationSlice:0
             destinationLevel:0
                   sliceCount:1
                   levelCount:1];
        [blit endEncoding];
    }
}

bool MetalRender::Impl::copyTradeWriterRenders(std::size_t index) const
{
    const auto& swap = feedback_swaps[index];
    // The next frame's first pass on the source clears it whatever happens to be visible.
    if (! swap.reader_in_frame) return true;
    if (swap.reader < static_skip.size() && static_skip[swap.reader] != 0) return false;
    return passDraws(swap.reader) || passClears(swap.reader);
}

id<MTLDepthStencilState> MetalRender::Impl::depthStencilFor(bool test, bool write,
                                                            MetalDepthCompare compare)
{
    const uint32_t key = (test ? 1u : 0u) | (write ? 2u : 0u) | (static_cast<uint32_t>(compare) << 2);
    if (auto found = depth_stencil_states.find(key); found != depth_stencil_states.end()) {
        return found->second;
    }
    MTLDepthStencilDescriptor* descriptor = [MTLDepthStencilDescriptor new];
    descriptor.depthCompareFunction       = static_cast<MTLCompareFunction>(compare);
    descriptor.depthWriteEnabled          = write ? YES : NO;
    id<MTLDepthStencilState> state = [device newDepthStencilStateWithDescriptor:descriptor];
    if (state != nil) depth_stencil_states.emplace(key, state);
    return state;
}

/// Zeroes every freshly allocated target once, at compile time.
///
/// A private Metal texture's initial contents are undefined. A scene may read a
/// target the graph never writes -- an effect input the author left empty -- and
/// without this that read would sample whatever the driver last left in that
/// memory, which is neither black nor the same twice.
bool MetalRender::Impl::clearTargetsOnce(const Scene& scene)
{
    if (defer_target_clears) return true;
    id<MTLCommandBuffer> command = [queue commandBuffer];
    if (command == nil) return fail("a Metal command buffer could not be created");
    std::unordered_set<const void*> cleared;
    for (const auto* table : { &targets, &ms_targets }) for (const auto& [name, texture] : *table) {
        if (preserved_targets.count((__bridge const void*)texture) != 0) continue;
        // Two keys may now name one texture. Clearing it twice is harmless but
        // pointless, and skipping the duplicate keeps the count honest.
        if (! cleared.insert((__bridge const void*)texture).second) continue;
        MTLRenderPassDescriptor* descriptor = [MTLRenderPassDescriptor renderPassDescriptor];
        AttachForClear(descriptor, texture, SceneTargetInitialClear(scene, name));
        id<MTLRenderCommandEncoder> encoder =
            [command renderCommandEncoderWithDescriptor:descriptor];
        if (encoder == nil) return fail("a render target could not be cleared");
        if (GpuLabelsEnabled()) encoder.label = GpuLabel("clear new target " + name);
        [encoder endEncoding];
    }
    [command commit];
    // Compile time, never the frame path: the first frame must not race the
    // clear of the targets it reads.
    [command waitUntilCompleted];
    return true;
}

bool MetalRender::Impl::prepareDraw(Scene& scene, std::size_t index, PreparedPass& out)
{
    const auto& desc = descriptions[index];
    auto*       mesh = desc.node->Mesh();
    if (mesh == nullptr) return fail("a draw step lost its mesh");
    if (desc.submesh_index >= mesh->Submeshes().size()) {
        return fail("a draw step names a submesh that does not exist");
    }
    const auto& draw = mesh->Submeshes()[desc.submesh_index];
    const auto* geometry = mesh->GeometryFor(draw);
    if (geometry == nullptr) return fail("a draw step names an invalid geometry source");
    const auto& submesh = *geometry;
    const auto* material = mesh->MaterialForSlot(desc.material_slot);
    if (material == nullptr || material->customShader.shader == nullptr) {
        return fail("a draw step lost its material");
    }
    // Held, not borrowed: the optional variant of this same program may be
    // collected from it many frames from now, and nothing else keeps it alive
    // for that long.
    out.program         = material->customShader.shader->metal_program;
    const auto* program = out.program.get();
    if (program == nullptr || ! program->ok()) {
        return fail("a shader could not be translated to Metal");
    }
    // A translated program the Metal compiler refuses is drawn with Wallpaper Engine's fallback
    // shader, as a stage that does not compile there is (`sub_1400D5070`): the pass keeps its
    // blending, depth and target, and draws dark red. The libraries are cached, so asking here
    // costs the compile the pipeline below would have made anyway.
    for (const auto& stage : program->stages) {
        std::string metal_error;
        if (MetalProgramCache::shared().libraryFor(device, stage, &metal_error) != nil) continue;
        auto fallback = shader::FallbackMetalProgram();
        if (fallback == nullptr) return fail(metal_error);
        LOG_ERROR("%s; %s is drawn with the fallback shader", metal_error.c_str(), material->name.c_str());
        out.program = std::move(fallback);
        program     = out.program.get();
        break;
    }
    out.variant_build = VariantBuild::Idle;
    out.video_planes  = VideoPlaneDraw {};

    std::string reflection_error;
    if (! ParseMetalShaderReflection(program->reflection_json, out.reflection, &reflection_error)) {
        return fail(reflection_error);
    }

    // ---- resource slots, matched on the original GLSL names.
    out.samplers.assign(desc.texture_keys.size(), nil);
    const auto* uniform_block = out.reflection.uniformBlock();
    out.uniform_size          = uniform_block != nullptr ? uniform_block->size : 0;
    // A custom program can consume projected light coordinates without sampling the image.
    // Matrix updates and image import are independent demands.
    if (scene.shadows.cookie_features && out.reflection.hasMember("g_LFeature_ShadowProjection"))
        cookie_projection_read = true;
    MetalResourcePlan plan;
    if (auto plan_error = BuildMetalResourcePlan(program->stages, uniform_block,
                                                 desc.texture_keys.size(),
                                                 out.reflection.active_texture_slots, plan);
        ! plan_error.empty()) {
        // Named, because "which shader" is the whole diagnosis for an author.
        return fail(plan_error + " (" + material->name + ")");
    }
    if (plan.has_chroma) {
        return fail("a shader binds a video plane the ordinary program has no use for");
    }
    out.texture_slots        = std::move(plan.texture_slots);
    // What each slot's texture and sampler are declared as (E 1.3): the texture binding names the
    // slot itself, the sampler `_we_Sampler_` and the slot.
    for (const auto& descriptor : out.reflection.descriptors) {
        constexpr std::string_view kSamplerPrefix = "_we_Sampler_";
        std::string_view           name           = descriptor.name;
        const bool sampler = name.starts_with(kSamplerPrefix);
        if (sampler) name.remove_prefix(kSamplerPrefix.size());
        const auto slot = render::CustomShaderTextureSlot(std::string(name));
        if (! slot.has_value() || *slot >= out.texture_slots.size()) continue;
        if (sampler) {
            out.texture_slots[*slot].comparison = descriptor.comparison;
        } else if (descriptor.kind == MetalDescriptorKind::SampledImage) {
            out.texture_slots[*slot].image = descriptor.image;
        }
    }
    out.vertex_uniform_slot  = plan.vertex_uniform_slot;
    out.fragment_uniform_slot = plan.fragment_uniform_slot;

    // ---- sprite sheets
    // The same rule `SceneToRenderGraph`'s `CheckAndSetSprite` applies: a
    // material slot naming a sheet gets its own copy of the animation, so two
    // layers sharing one sheet keep independent playback. Render targets and
    // special textures are never sheets.
    out.sprites.clear();
    for (std::size_t i = 0; i < desc.texture_keys.size(); ++i) {
        const auto& key = desc.texture_keys[i];
        if (key.empty() || IsSpecTex(key)) continue;
        const auto found = scene.textures.find(key);
        if (found == scene.textures.end() || ! found->second.isSprite) continue;
        if (found->second.spriteAnim.numFrames() == 0) continue;
        out.sprites[i] = found->second.spriteAnim;
    }

    // ---- textures
    bool reads_cookie = false;
    if (desc.light_cookie_slots != 0) {
        for (std::size_t i = 0; i < out.texture_slots.size() && i < 32; ++i)
            reads_cookie = reads_cookie || ((desc.light_cookie_slots & (1u << i)) != 0 &&
                                           out.texture_slots[i].bound());
    }
    if (reads_cookie) prepareLightCookies(scene);
    const auto missing_image = [&](std::size_t slot) {
        std::string message = "an image a layer needs could not be loaded: slot " +
                              std::to_string(slot) + " (" + material->name + ")";
        if (! desc.texture_keys[slot].empty()) message += ": " + desc.texture_keys[slot];
        return fail(std::move(message));
    };
    out.unproduced_input = false;
    for (std::size_t i = 0; i < desc.texture_keys.size(); ++i) {
        if (! out.texture_slots[i].bound()) continue;
        // No name at all is not an image that failed to load here: nothing in
        // the scene was going to produce it, on either renderer. A name that
        // does not load is still a whole-scene fallback below.
        if (desc.texture_keys[i].empty()) {
            if (! out.unproduced_input) {
                LOG_INFO("metal render: %s samples slot %zu, which nothing in the scene produces; "
                         "the step is skipped",
                         material->name.c_str(), i);
            }
            out.unproduced_input = true;
            continue;
        }
        id<MTLSamplerState> sampler = nil;
        id<MTLTexture> texture = resolveTexture(scene, desc.texture_keys[i], &sampler);
        // A video texture has no frame yet at compile time, which is not a
        // missing image: the first `beginFrame` produces one.
        if (texture == nil && ! video.owns(desc.texture_keys[i])) {
            return missing_image(i);
        }
        // A comparison sampler compares with D3D's func 5 (GREATER), filters linearly and reads
        // the border, transparent black, outside the texture (E 1.3).
        if (out.texture_slots[i].comparison) {
            TextureSample compare;
            compare.wrapS     = TextureWrap::CLAMP_TO_BORDER;
            compare.wrapT     = TextureWrap::CLAMP_TO_BORDER;
            compare.magFilter = TextureFilter::LINEAR;
            compare.minFilter = TextureFilter::LINEAR;
            compare.compare   = TextureSample::Compare::Greater;
            sampler           = samplerFor(compare);
        } else if (i < desc.border_slots.size() && desc.border_slots[i]) {
            // A slot naming an `_alias_*` texture samples its target through Wallpaper Engine's
            // alias wrapper (`sub_14009ACD0`, E-D6): the target's filter, never anisotropic, and
            // the border, transparent black, outside 0..1.
            const auto&   key    = desc.texture_keys[i];
            TextureSample border {};
            if (const auto* target = scene.FindRenderTarget(key); target != nullptr) {
                border = target->sample;
            } else if (const auto found = scene.textures.find(key); found != scene.textures.end()) {
                border = found->second.sample;
            }
            border.wrapS         = TextureWrap::CLAMP_TO_BORDER;
            border.wrapT         = TextureWrap::CLAMP_TO_BORDER;
            border.maxAnisotropy = 1;
            sampler              = samplerFor(border);
        }
        out.samplers[i] = sampler;
        // A sheet spread over several images must have every one of them, or a
        // frame would silently fall back to the first sheet mid-animation.
        const auto sprite = out.sprites.find(i);
        if (sprite == out.sprites.end()) continue;
        const auto imported = images.find(desc.texture_keys[i]);
        std::size_t needed = 1;
        for (std::size_t frame = 0; frame < sprite->second.numFrames(); ++frame) {
            const auto image_id = sprite->second.FrameAt(frame).imageId;
            if (image_id >= 0) needed = std::max(needed, static_cast<std::size_t>(image_id) + 1);
        }
        if (imported == images.end() || imported->second.size() < needed) {
            return fail("a sprite sheet is missing one of its images: " + desc.texture_keys[i]);
        }
    }

    // ---- vertex layout
    MTLVertexDescriptor* vertex_descriptor = [MTLVertexDescriptor new];
    uint64_t             layout_id         = 0xcbf29ce484222325ULL;
    out.vertex_buffers.clear();
    out.vertex_buffer_slots.clear();
    out.vertex_count = 0;
    if (submesh.VertexCount() == 0) return fail("a draw step has no vertices");
    if (submesh.VertexCount() > kVertexBufferTopIndex) {
        return fail("a draw step needs more vertex buffers than Metal can bind");
    }

    const bool dynamic_vertices = mesh->Dynamic() && submesh.dynamic_vertices.value_or(true);
    const bool dynamic_indices = mesh->Dynamic() && submesh.IndexCount() != 0 &&
        submesh.dynamic_indices.value_or(true);
    out.dynamic_mesh = dynamic_vertices || dynamic_indices;
    const bool shared_streams = mesh->SharesGeometryUpdates() || draw.geometry_source.has_value();
    const auto geometry_owner = shared_streams ? mesh->GeometryStorage()
        : scene.reflection.requested && scene.reflection_enabled
            ? std::shared_ptr<const void>(scene.sceneGraph, mesh)
                                     : std::shared_ptr<const void>{};
    const GeometryKey geometry_key {reinterpret_cast<uintptr_t>(geometry_owner.get()),
        draw.geometry_source.value_or(desc.submesh_index), dynamic_vertices, dynamic_indices};
    std::shared_ptr<SharedGeometry> cached_geometry;
    if (geometry_owner) {
        if (const auto found = shared_geometry.find(geometry_key); found != shared_geometry.end())
            cached_geometry = found->second.lock();
    }
    out.dynamic_vertex_rings.clear();
    out.dynamic_vertex_strides.clear();
    out.dynamic_vertex_capacities.clear();
    out.dynamic_vertex_attributes.clear();
    out.dynamic_index_ring.clear();
    out.dynamic_uploaded_generation.assign(out.dynamic_mesh && !geometry_owner ? kFramesInFlight : 0, 0);

    std::vector<Map<std::string, SceneVertexArray::SceneVertexAttributeOffset>> attribute_maps;
    attribute_maps.reserve(submesh.VertexCount());
    for (std::size_t i = 0; i < submesh.VertexCount(); ++i) {
        const auto&     vertex = submesh.GetVertexArray(i);
        const NSUInteger slot  = kVertexBufferTopIndex - i;
        attribute_maps.push_back(vertex.GetAttrOffsetMap());

        if (out.dynamic_mesh) {
            out.dynamic_vertex_strides.push_back(vertex.OneSizeOf());
            out.dynamic_vertex_capacities.push_back(vertex.CapacitySizeOf());
            out.dynamic_vertex_attributes.push_back(vertex.Attributes());
        }
        if (dynamic_vertices) {
            // Capacity, not the current size: a particle mesh is empty until
            // the first emission, and the storage has to be the one the
            // simulation's maximum needs from then on.
            const std::size_t capacity = vertex.CapacitySizeOf();
            if (capacity == 0) return fail("a draw step has an empty vertex buffer");
            std::vector<id<MTLBuffer>> ring;
            if (cached_geometry) ring = cached_geometry->vertex_rings[i];
            else {
                ring.reserve(kFramesInFlight);
                for (NSUInteger f = 0; f < kFramesInFlight; ++f) {
                    id<MTLBuffer> buffer = [device newBufferWithLength:capacity
                                                               options:MTLResourceStorageModeShared];
                    if (buffer == nil) return fail("a vertex buffer could not be allocated");
                    ring.push_back(buffer);
                }
            }
            out.dynamic_vertex_rings.push_back(std::move(ring));
            out.vertex_buffers.push_back(nil);
            out.vertex_buffer_slots.push_back(slot);
        } else {
            if (vertex.DataSizeOf() == 0) return fail("a draw step has an empty vertex buffer");
            id<MTLBuffer> buffer = cached_geometry ? cached_geometry->vertices[i] :
                                  [device newBufferWithBytes:vertex.Data()
                                                       length:vertex.DataSizeOf()
                                                      options:MTLResourceStorageModeShared];
            if (buffer == nil) return fail("a vertex buffer could not be allocated");
            out.vertex_buffers.push_back(buffer);
            out.vertex_buffer_slots.push_back(slot);
            out.vertex_count += static_cast<uint32_t>(vertex.DataSize() / vertex.OneSize());
            if (out.dynamic_mesh) out.dynamic_vertex_rings.emplace_back();
        }

        vertex_descriptor.layouts[slot].stride       = vertex.OneSizeOf();
        vertex_descriptor.layouts[slot].stepFunction = MTLVertexStepFunctionPerVertex;
        vertex_descriptor.layouts[slot].stepRate     = 1;
        layout_id = layout_id * 1099511628211ULL + vertex.OneSizeOf();
    }

    PositionAttribute position_attribute;
    for (const auto& input : out.reflection.inputs) {
        const auto format = ToMetalVertexFormat(input.format);
        if (format == MTLVertexFormatInvalid) {
            return fail("a shader uses a vertex format the native renderer does not recognise: " +
                        input.format);
        }
        // The buffer that actually carries this attribute, falling back to the
        // first one when a shader declares an input the mesh does not provide.
        std::size_t source   = 0;
        std::size_t offset   = 0;
        bool        provided = false;
        for (std::size_t i = 0; i < attribute_maps.size(); ++i) {
            const auto found = attribute_maps[i].find(input.name);
            if (found == attribute_maps[i].end()) continue;
            source   = i;
            offset   = found->second.offset;
            provided = true;
            break;
        }
        // The fallback below is tolerable for an input a shader never really
        // uses. Bone indices are not that: read from whatever sits at offset
        // zero they index the bone array with a position's bit pattern.
        if (! provided && (input.name == WE_IN_BLENDINDICES || input.name == WE_IN_BLENDWEIGHTS)) {
            return fail("a puppet shader is bound to a mesh without bone weights");
        }
        if (out.reflection.vertex_position.has_value() &&
            input.name == out.reflection.vertex_position->input) {
            position_attribute = PositionAttribute {
                .provided = provided,
                .buffer   = source,
                .offset   = offset,
                .stride   = submesh.GetVertexArray(source).OneSizeOf(),
                .format   = input.format,
            };
        }
        vertex_descriptor.attributes[input.location].format      = format;
        vertex_descriptor.attributes[input.location].offset      = offset;
        vertex_descriptor.attributes[input.location].bufferIndex =
            out.vertex_buffer_slots[source];
        layout_id = layout_id * 1099511628211ULL + (input.location * 31 + offset);
    }

    // A resource slot that collides with a vertex buffer slot would silently
    // overwrite one with the other.
    for (const auto slot : out.vertex_buffer_slots) {
        if (out.vertex_uniform_slot >= 0 &&
            static_cast<NSUInteger>(out.vertex_uniform_slot) == slot) {
            return fail("a shader binds a uniform block where a vertex buffer has to go");
        }
    }

    // ---- indices
    if (submesh.IndexCount() > 0) {
        const auto& indices = submesh.GetIndexArray(0);
        out.index_type         = indices.Width() == SceneIndexWidth::UInt32 ? MTLIndexTypeUInt32
                                                                           : MTLIndexTypeUInt16;
        out.index_element_size = indices.ElementSize();
        // Packed 16-bit indices occupy a 32-bit array; 32-bit indices occupy
        // one slot each. DrawIndexCount() is the number of indices to draw.
        if (dynamic_indices) {
            out.dynamic_index_capacity = indices.CapacitySizeof();
            if (out.dynamic_index_capacity == 0) {
                return fail("a draw step has an empty index buffer");
            }
            if (cached_geometry) out.dynamic_index_ring = cached_geometry->index_ring;
            else {
                out.dynamic_index_ring.reserve(kFramesInFlight);
                for (NSUInteger f = 0; f < kFramesInFlight; ++f) {
                    id<MTLBuffer> buffer =
                        [device newBufferWithLength:out.dynamic_index_capacity
                                            options:MTLResourceStorageModeShared];
                    if (buffer == nil) return fail("an index buffer could not be allocated");
                    out.dynamic_index_ring.push_back(buffer);
                }
            }
            // Filled per frame from the simulation's own render count; zero
            // live particles is a frame that draws nothing, not a failure.
            out.index_count = 0;
        } else {
            const uint64_t count = indices.DrawIndexCount();
            const uint64_t bytes = indices.DrawIndexBytes();
            if (count > std::numeric_limits<uint32_t>::max()) {
                return fail("an index buffer is larger than a draw can address");
            }
            if (count > 0 && bytes == 0) {
                return fail("index byte capacity overflowed");
            }
            out.index_count = static_cast<uint32_t>(count);
            out.draw_ranges = draw.DrawRanges();
            if (out.index_count > 0) {
                out.index_buffer = cached_geometry ? cached_geometry->index :
                                   [device newBufferWithBytes:indices.Data()
                                                        length:static_cast<NSUInteger>(bytes)
                                                       options:MTLResourceStorageModeShared];
                if (out.index_buffer == nil) return fail("an index buffer could not be allocated");
            }
        }
    } else if (out.dynamic_mesh) {
        // A text layer's card carries no index stream: four corners drawn as a
        // triangle strip, exactly like the immutable card meshes below. The
        // count is re-read from the uploaded array every frame, because a
        // relayout rewrites the corners in place.
        out.vertex_count = static_cast<uint32_t>(submesh.GetVertexArray(0).VertexCount());
    }
    if (geometry_owner) {
        if (!cached_geometry) {
            cached_geometry = std::make_shared<SharedGeometry>();
            cached_geometry->owner = geometry_owner;
            cached_geometry->vertices = out.vertex_buffers;
            cached_geometry->vertex_rings = out.dynamic_vertex_rings;
            cached_geometry->index = out.index_buffer;
            cached_geometry->index_ring = out.dynamic_index_ring;
            cached_geometry->uploaded_generation.assign(out.dynamic_mesh ? kFramesInFlight : 0, 0);
            shared_geometry[geometry_key] = cached_geometry;
        }
        out.shared_geometry = std::move(cached_geometry);
    }

    // ---- pipeline
    const auto  target = targets.find(desc.target_key);
    if (target == targets.end()) return fail("a draw step targets an image that does not exist");

    // A depth-only draw (a shadow caster) writes into its target as a depth attachment and
    // has no colour attachment at all.
    const bool depth_attached =
        desc.depth_test || desc.depth_only || desc.scene_depth_attachment || desc.shares_depth_attachment;
    MetalPipelineKey key {
        .program_id       = ProgramContentId(program->stages),
        .vertex_layout_id = layout_id,
        .blend            = ToMetalBlendState(desc.blend, desc.alpha_rule, desc.samples),
        .color_format     = desc.depth_only ? MetalPixelFormat::Invalid
                                            : static_cast<MetalPixelFormat>(target->second.pixelFormat),
        .depth_format     = depth_attached ? MetalPixelFormat::Depth32Float
                                           : MetalPixelFormat::Invalid,
        .depth_compare    = desc.depth_test ? desc.depth_compare : MetalDepthCompare::Never,
        .sample_count     = desc.samples,
        .write_alpha      = desc.write_alpha,
        .depth_test       = desc.depth_test,
        .depth_write      = desc.depth_write,
    };
    if (desc.depth_only && target->second.pixelFormat != MTLPixelFormatDepth32Float) {
        return fail("a depth-only draw targets an image that holds no depth");
    }
    out.pipeline = pipelineFor(key, program->stages, vertex_descriptor);
    if (out.pipeline == nil) return fail(last_error.empty() ? "a shader pipeline could not be "
                                                             "created"
                                                            : last_error);
    out.sample_pipelines[desc.samples] = out.pipeline;
    if (desc.sort_owner && !desc.force_single_sample && sorting_sample_targets.contains(desc.target_key) && target_samples.contains(desc.target_key)) {
        for (const auto count : {1u, target_samples.at(desc.target_key)}) {
            if (out.sample_pipelines.contains(count)) continue;
            key.sample_count = count;
            key.blend = ToMetalBlendState(desc.blend, desc.alpha_rule, count);
            auto alternate = pipelineFor(key, program->stages, vertex_descriptor);
            if (alternate == nil) return fail("a sorted draw's sample-count pipeline could not be created");
            out.sample_pipelines[count] = alternate;
        }
    }
    out.depth_test     = desc.depth_test;
    out.depth_write    = desc.depth_write;
    out.depth_stencil = desc.depth_test
        ? depthStencilFor(true, desc.depth_write, desc.depth_compare) : nil;
    // A shared scene-depth encoder can transition from a depth-writing draw to
    // one whose depth test is disabled. Metal forbids binding nil to reset the
    // prior state, so prepare one legal disabled state only for that path.
    if (depth_attached && !desc.depth_test && disabled_depth_stencil == nil) {
        disabled_depth_stencil = depthStencilFor(false, false,
            static_cast<MetalDepthCompare>(MTLCompareFunctionAlways));
        if (disabled_depth_stencil == nil)
            return fail("the disabled depth state could not be prepared");
    }
    if (desc.depth_test && out.depth_stencil == nil) {
        return fail("a depth-stencil state could not be created");
    }
    const auto& depths = desc.samples > 1 ? ms_depth_targets : depth_targets;
    if (desc.depth_test && ! desc.depth_only && ! depths.contains(desc.target_key)) {
        return fail("a depth-tested pass has no depth attachment");
    }
    // Kept for the optional variant, which is built later against the identical
    // vertex layout. The descriptor is finished at this point and nothing
    // mutates it afterwards.
    out.vertex_descriptor = vertex_descriptor;
    out.vertex_layout_id  = layout_id;
    prepareOverwriteProof(desc, out, position_attribute);
    prepareNoopProof(desc, out);

    // ---- uniform initial state
    auto* updater = scene.shaderValueUpdater.get();
    if (updater != nullptr) {
        auto exists_op = [&out](std::string_view name) { return out.reflection.hasMember(name); };
        updater->InitUniforms(desc.node, desc.material_slot, exists_op);
    }
    return true;
}

bool MetalRender::Impl::installVideoPlaneDraw(Scene& scene, std::size_t index, PreparedPass& out,
                                              const SceneMetalVideoPlaneVariant& variant,
                                              std::map<uint32_t, id<MTLRenderPipelineState>> pipelines)
{
    out.video_planes = VideoPlaneDraw {};
    if (pipelines.empty()) return false;

    const auto& desc = descriptions[index];
    const auto  slot = static_cast<std::size_t>(variant.slot);
    // Everything below refuses rather than substitutes: a variant that does not
    // line up with this pass leaves the material converting, which is what it
    // did before the variant existed.
    const auto refuse = [&](const std::string& reason) {
        LOG_INFO("metal video plane variant unused for pass %zu: %s", index, reason.c_str());
        out.video_planes = VideoPlaneDraw {};
        return false;
    };

    if (slot >= desc.texture_keys.size() || desc.texture_keys[slot].empty()) {
        return refuse("the variant names a texture slot this pass does not bind");
    }
    if (! video.owns(desc.texture_keys[slot])) {
        return refuse("the slot the variant samples is not a video this backend plays");
    }

    VideoPlaneDraw draw;
    draw.slot = slot;
    std::string reflection_error;
    if (! ParseMetalShaderReflection(variant.reflection_json, draw.reflection,
                                     &reflection_error)) {
        return refuse(reflection_error);
    }
    const auto* uniform_block = draw.reflection.uniformBlock();
    draw.uniform_size         = uniform_block != nullptr ? uniform_block->size : 0;

    MetalResourcePlan plan;
    if (auto plan_error = BuildMetalResourcePlan(variant.stages, uniform_block,
                                                 desc.texture_keys.size(),
                                                 draw.reflection.active_texture_slots, plan);
        ! plan_error.empty()) {
        return refuse(plan_error);
    }
    if (! plan.has_chroma || plan.chroma_slot != slot) {
        return refuse("the variant declares no chroma plane for the slot it was built for");
    }
    if (! plan.texture_slots[slot].bound()) {
        return refuse("the variant does not bind the luma plane");
    }
    draw.texture_slots         = std::move(plan.texture_slots);
    draw.chroma                = plan.chroma;
    draw.vertex_uniform_slot   = plan.vertex_uniform_slot;
    draw.fragment_uniform_slot = plan.fragment_uniform_slot;

    // The colour constants are written per frame from the decoded frame's own
    // colorimetry, so a variant whose block does not carry them would sample
    // planes and convert them with zeroes.
    draw.range_uniform  = VideoRangeUniformName(slot);
    draw.matrix_uniform = VideoMatrixUniformName(slot);
    draw.uv_transform_uniform = "_we_VideoUvTransform" + std::to_string(slot);
    draw.uv_offset_uniform = "_we_VideoUvOffset" + std::to_string(slot);
    if (! draw.reflection.hasMember(draw.range_uniform) ||
        ! draw.reflection.hasMember(draw.matrix_uniform) ||
        ! draw.reflection.hasMember(draw.uv_transform_uniform) ||
        ! draw.reflection.hasMember(draw.uv_offset_uniform)) {
        return refuse("the variant carries incomplete colour or display constants for the plane it samples");
    }

    const auto texture = scene.textures.find(desc.texture_keys[slot]);
    draw.chroma_sampler =
        chromaSamplerFor(texture != scene.textures.end() ? texture->second.sample
                                                         : TextureSample {});
    if (draw.chroma_sampler == nil) {
        return refuse("a chroma sampler could not be created");
    }

    // Its own uniform storage, one buffer per in-flight frame, allocated now
    // because only now is the variant's block size known.
    if (draw.uniform_size > 0) {
        draw.uniform_ring.reserve(kFramesInFlight);
        for (NSUInteger f = 0; f < kFramesInFlight; ++f) {
            id<MTLBuffer> buffer = [device newBufferWithLength:draw.uniform_size
                                                       options:MTLResourceStorageModeShared];
            if (buffer == nil) return refuse("the variant's uniform storage could not be created");
            draw.uniform_ring.push_back(buffer);
        }
    }

    draw.sample_pipelines = std::move(pipelines);
    draw.pipeline    = draw.sample_pipelines.at(desc.samples);
    draw.ready       = true;
    out.video_planes = std::move(draw);
    return true;
}

bool MetalRender::Impl::pumpVideoPlaneVariants(Scene& scene, bool planes_enabled)
{
    bool changed = false;
    // ---- results that arrived since the last frame
    std::vector<VariantPipelineMailbox::Entry> arrived;
    if (variant_mailbox != nullptr) {
        const std::lock_guard lock { variant_mailbox->mutex };
        arrived.swap(variant_mailbox->ready);
    }
    for (auto& entry : arrived) {
        if (entry.generation != graph_generation) continue;
        if (entry.description_index >= prepared.size()) continue;
        auto& pass = prepared[entry.description_index];
        if (pass.variant_build != VariantBuild::Building) continue;
        const auto variant = pass.program != nullptr ? pass.program->videoPlanes() : nullptr;
        if (entry.pipelines.empty() || variant == nullptr || ! variant->ok()) {
            if (! entry.error.empty()) {
                LOG_INFO("metal video plane variant pipeline not built: %s", entry.error.c_str());
            }
            pass.variant_build = VariantBuild::Refused;
            continue;
        }
        // Adopted at a frame boundary, before anything in this frame is
        // encoded, so the switch happens between frames and never inside one.
        const bool was_ready = pass.video_planes.ready;
        pass.variant_build = installVideoPlaneDraw(scene, entry.description_index, pass, *variant,
                                                   std::move(entry.pipelines))
                                 ? VariantBuild::Ready
                                 : VariantBuild::Refused;
        changed |= pass.video_planes.ready != was_ready;
    }

    // ---- builds worth starting now
    //
    // Nothing at all while the feature is off: an optional pipeline that
    // nothing would select is pure cost, and creating it anyway is exactly the
    // "it is already compiled, so it is free" mistake.
    if (! planes_enabled) return changed;

    for (std::size_t i = 0; i < prepared.size() && i < descriptions.size(); ++i) {
        auto& pass = prepared[i];
        if (pass.kind != MetalPassKind::CustomShader) continue;
        if (pass.variant_build != VariantBuild::Idle) continue;
        if (pass.program == nullptr || ! pass.program->hasVideoPlaneCandidate()) continue;

        switch (pass.program->videoPlaneState()) {
        case SceneMetalVariantState::None:
        case SceneMetalVariantState::Pending:
            // The translation is not here yet. Asking again next frame costs a
            // comparison; the wallpaper is drawing meanwhile.
            continue;
        case SceneMetalVariantState::Failed:
            // Remembered, so the same hopeless variant is not reconsidered on
            // every frame for the life of this scene.
            pass.variant_build = VariantBuild::Refused;
            continue;
        case SceneMetalVariantState::Ready: break;
        }

        const auto variant = pass.program->videoPlanes();
        if (variant == nullptr || ! variant->ok()) {
            pass.variant_build = VariantBuild::Refused;
            continue;
        }
        const auto& desc = descriptions[i];
        const auto  slot = static_cast<std::size_t>(variant->slot);
        if (slot >= desc.texture_keys.size() || desc.texture_keys[slot].empty() ||
            ! video.owns(desc.texture_keys[slot])) {
            pass.variant_build = VariantBuild::Refused;
            continue;
        }
        const auto target = targets.find(desc.target_key);
        if (target == targets.end() || pass.vertex_descriptor == nil) {
            pass.variant_build = VariantBuild::Refused;
            continue;
        }

        const MetalPipelineKey key {
            .program_id       = ProgramContentId(variant->stages),
            .vertex_layout_id = pass.vertex_layout_id,
            .blend            = ToMetalBlendState(desc.blend, desc.alpha_rule, desc.samples),
            .color_format     = static_cast<MetalPixelFormat>(target->second.pixelFormat),
            .depth_format     = (desc.depth_test || desc.scene_depth_attachment || desc.shares_depth_attachment)
                                    ? MetalPixelFormat::Depth32Float : MetalPixelFormat::Invalid,
            .depth_compare    = desc.depth_test ? MetalDepthCompare::LessEqual
                                                : MetalDepthCompare::Never,
            .sample_count     = desc.samples,
            .write_alpha      = desc.write_alpha,
            .depth_test       = desc.depth_test,
            .depth_write      = desc.depth_write,
        };

        std::vector<MetalPipelineKey> pipeline_keys { key };
        if (sorting_sample_targets.contains(desc.target_key) && target_samples.contains(desc.target_key)) {
            for (const auto count : {1u, target_samples.at(desc.target_key)}) {
                if (count == key.sample_count) continue;
                auto alternate = key;
                alternate.sample_count = count;
                alternate.blend = ToMetalBlendState(desc.blend, desc.alpha_rule, count);
                pipeline_keys.push_back(alternate);
            }
        }

        if (variant_queue == nullptr) {
            dispatch_queue_attr_t attributes = dispatch_queue_attr_make_with_qos_class(
                DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
            variant_queue = dispatch_queue_create("owe.metal.optional-variant", attributes);
        }
        if (variant_queue == nullptr) {
            pass.variant_build = VariantBuild::Refused;
            continue;
        }

        pass.variant_build = VariantBuild::Building;
        // Everything the build reads is copied here, on this thread: the queue
        // touches no scene, no graph and no renderer state, and posts one
        // finished pipeline into a box the next frame boundary reads.
        auto                 mailbox    = variant_mailbox;
        const auto           generation = graph_generation;
        const auto           index      = i;
        id<MTLDevice>        build_device      = device;
        MTLVertexDescriptor* build_descriptor  = pass.vertex_descriptor;
        auto                 stages            = variant->stages;
        const std::string    archive_root      = pipeline_archive_root;
        dispatch_async(variant_queue, ^{
            std::string error;
            std::map<uint32_t, id<MTLRenderPipelineState>> pipelines;
            for (const auto& pipeline_key : pipeline_keys) {
                auto pipeline = MetalProgramCache::shared().pipelineFor(
                    build_device, pipeline_key, stages, build_descriptor, archive_root, &error);
                if (pipeline == nil) { pipelines.clear(); break; }
                pipelines.emplace(pipeline_key.sample_count, pipeline);
            }
            if (mailbox == nullptr) return;
            const std::lock_guard lock { mailbox->mutex };
            mailbox->ready.push_back(VariantPipelineMailbox::Entry {
                .description_index = index,
                .generation        = generation,
                .pipelines         = std::move(pipelines),
                .error             = std::move(error),
            });
        });
    }
    return changed;
}

void MetalRender::Impl::updateVideoDemand(bool planes_enabled)
{
    video_planes_applied = planes_enabled;
    if (video.empty()) {
        video.setDemand({});
        return;
    }
    // Accumulated over every consumer of every key: one conversion serves all
    // the consumers that need an image, and no conversion is encoded when none
    // of them does.
    std::map<std::string, VideoConsumerDemand> demand;
    for (std::size_t i = 0; i < descriptions.size() && i < prepared.size(); ++i) {
        const auto& desc = descriptions[i];
        if (desc.kind != MetalPassKind::CustomShader) continue;
        const auto& pass = prepared[i];
        for (std::size_t t = 0; t < desc.texture_keys.size(); ++t) {
            const auto& key = desc.texture_keys[t];
            if (key.empty() || ! video.owns(key)) continue;
            const bool direct =
                planes_enabled && pass.video_planes.ready && pass.video_planes.slot == t;
            auto [entry, inserted] = demand.try_emplace(key, VideoConsumerDemand { false, false });
            (void)inserted;
            if (direct) {
                entry->second.planes = true;
            } else {
                entry->second.rgb = true;
            }
        }
    }
    video.setDemand(std::move(demand));
}

void MetalRender::Impl::selectVideoPlaneDraws(bool planes_enabled)
{
    video_plane_active.assign(prepared.size(), uint8_t { 0 });
    if (! planes_enabled || video.empty()) return;
    for (std::size_t i = 0; i < prepared.size() && i < descriptions.size(); ++i) {
        const auto& pass = prepared[i];
        if (! pass.video_planes.ready) continue;
        const auto& desc = descriptions[i];
        if (pass.video_planes.slot >= desc.texture_keys.size()) continue;
        // The frame the decoder actually produced decides, every frame: the
        // same file is BGRA under software decode and NV12 under VideoToolbox,
        // and either can take over without the scene being reparsed.
        if (! video.planes(desc.texture_keys[pass.video_planes.slot]).valid()) continue;
        video_plane_active[i] = 1;
    }
}

bool MetalRender::Impl::uploadDynamicMesh(PreparedPass& pass, const ScenePassDescription& desc,
                                         std::string* error)
{
    const auto set_error = [error](std::string message) {
        if (error != nullptr) *error = std::move(message);
        return false;
    };
    if (desc.node == nullptr) return set_error("a draw step lost its node");
    auto* mesh = desc.node->Mesh();
    if (mesh == nullptr) return set_error("a draw step lost its mesh");
    if (desc.submesh_index >= mesh->Submeshes().size()) {
        return set_error("a draw step names a submesh that does not exist");
    }
    const auto& draw = mesh->Submeshes()[desc.submesh_index];
    const auto* geometry = mesh->GeometryFor(draw);
    if (geometry == nullptr) return set_error("a draw step names an invalid geometry source");
    const auto& submesh = *geometry;
    // Indexed or not is a property of the shape prepared, so both have to still
    // agree: a mesh that grew or lost an index stream would otherwise be
    // reinterpreted against storage built for the other shape.
    const bool prepared_indices = pass.index_buffer != nil || !pass.dynamic_index_ring.empty();
    if (submesh.VertexCount() != pass.dynamic_vertex_rings.size() ||
        (submesh.IndexCount() != 0) != prepared_indices) {
        return set_error("a dynamic mesh changed its binding shape after preparation");
    }

    const std::size_t slot = static_cast<std::size_t>(frame_slot) % kFramesInFlight;
    // The draw count comes from the simulation every frame. When the revision
    // already in this slot's storage is the current one, nothing is copied and
    // the count read here still describes exactly those bytes.
    const bool indexed = prepared_indices;
    if (indexed) {
        const auto& indices = submesh.GetIndexArray(0);
        if (indices.Width() != (pass.index_type == MTLIndexTypeUInt32 ? SceneIndexWidth::UInt32
                                                                      : SceneIndexWidth::UInt16)) {
            return set_error("a dynamic mesh changed its index width after preparation");
        }
        const uint64_t count = indices.DrawIndexCount();
        const uint64_t bytes = indices.DrawIndexBytes();
        if (count > std::numeric_limits<uint32_t>::max() || (count > 0 && bytes == 0)) {
            return set_error("a dynamic mesh's index count is not addressable");
        }
        pass.index_count = static_cast<uint32_t>(count);
        pass.draw_ranges = draw.DrawRanges();
    } else {
        pass.vertex_count = static_cast<uint32_t>(submesh.GetVertexArray(0).VertexCount());
    }

    const uint64_t generation = mesh->DirtyGeneration();
    auto& uploaded_generation = pass.shared_geometry
        ? pass.shared_geometry->uploaded_generation : pass.dynamic_uploaded_generation;
    if (slot < uploaded_generation.size() &&
        uploaded_generation[slot] == generation && generation != 0) {
        return true;
    }
    // Only what the draw reads and the slot does not hold yet is copied: an indexed draw reads
    // the vertices its writer says it filled this frame, not the array's high-water mark, and
    // index bytes this slot already holds of the same content stay. Particles rewrite their
    // vertices from the first one every frame and only ever extend their index pattern.
    const bool delta = DynamicUploadDeltaSwitch().load(std::memory_order_relaxed);
    auto& index_content = pass.shared_geometry
        ? pass.shared_geometry->index_content : pass.dynamic_index_content;
    if (index_content.size() < kFramesInFlight) index_content.resize(kFramesInFlight);

    for (std::size_t i = 0; i < submesh.VertexCount(); ++i) {
        const auto& vertex = submesh.GetVertexArray(i);
        if (vertex.OneSizeOf() != pass.dynamic_vertex_strides[i]) {
            return set_error("a dynamic mesh outgrew the storage prepared for it");
        }
        if (vertex.DataSizeOf() > pass.dynamic_vertex_capacities[i]) {
            if (pass.shared_geometry)
                return set_error("shared model geometry grew without replacing its layout");
            // A mesh an event rewrites (a text layer's glyphs) grows in place: new storage for
            // every slot of the ring, which command buffers in flight still hold the old of. A
            // per-frame mesh has a fixed maximum and outgrowing it is a fault.
            if (! mesh->UpdatesOnEvent()) return set_error("a dynamic mesh outgrew the storage prepared for it");
            const std::size_t capacity = std::max(vertex.CapacitySizeOf(), pass.dynamic_vertex_capacities[i] * 2);
            for (auto& buffer : pass.dynamic_vertex_rings[i]) {
                buffer = [device newBufferWithLength:capacity options:MTLResourceStorageModeShared];
                if (buffer == nil) return set_error("a vertex buffer could not be allocated");
            }
            pass.dynamic_vertex_capacities[i] = capacity;
            std::fill(uploaded_generation.begin(), uploaded_generation.end(), 0);
            refreshGeometryBufferBytesGauge();
        }
        const auto& attributes = vertex.Attributes();
        if (! std::equal(attributes.begin(), attributes.end(),
                         pass.dynamic_vertex_attributes[i].begin(),
                         pass.dynamic_vertex_attributes[i].end(),
                         [](const auto& a, const auto& b) {
                             return a.name == b.name && a.type == b.type && a.padding == b.padding;
                         })) {
            return set_error("a dynamic mesh changed its vertex layout after preparation");
        }
        if (vertex.DataSizeOf() == 0) continue;
        if (pass.dynamic_vertex_rings[i].empty()) continue;
        const std::size_t vertex_bytes = delta && indexed ? vertex.DrawnSizeOf() : vertex.DataSizeOf();
        if (vertex_bytes == 0) continue;
        auto* destination = static_cast<float*>(pass.dynamic_vertex_rings[i][slot].contents);
        vertex.CopyTo({destination, vertex_bytes / sizeof(float)});
        dynamic_vertex_upload_bytes += vertex_bytes;
        if (mesh->SharesGeometryUpdates()) model_data_upload_bytes += vertex_bytes;
    }

    if (indexed && !pass.dynamic_index_ring.empty()) {
        const auto&       live_indices = submesh.GetIndexArray(0);
        const std::size_t index_bytes  = live_indices.DrawIndexBytes();
        if (index_bytes > pass.dynamic_index_capacity) {
            if (pass.shared_geometry)
                return set_error("shared model indices grew without replacing their layout");
            if (! mesh->UpdatesOnEvent()) {
                return set_error("a dynamic mesh outgrew the index storage prepared for it");
            }
            const std::size_t capacity = std::max<std::size_t>(live_indices.CapacitySizeof(), pass.dynamic_index_capacity * 2);
            for (auto& buffer : pass.dynamic_index_ring) {
                buffer = [device newBufferWithLength:capacity options:MTLResourceStorageModeShared];
                if (buffer == nil) return set_error("an index buffer could not be allocated");
            }
            pass.dynamic_index_capacity = capacity;
            std::fill(index_content.begin(), index_content.end(), IndexSlotContent {});
            refreshGeometryBufferBytesGauge();
        }
        if (pass.index_count > 0 && index_bytes == 0) {
            return set_error("a dynamic mesh's index byte capacity overflowed");
        }
        if (index_bytes > 0) {
            auto&          held     = index_content[slot];
            const uint64_t revision = live_indices.ContentRevision();
            const bool     same     = delta && held.revision == revision;
            const std::size_t from  = same ? std::min(held.bytes, index_bytes) : 0;
            if (index_bytes > from) {
                std::memcpy(static_cast<uint8_t*>(pass.dynamic_index_ring[slot].contents) + from,
                            reinterpret_cast<const uint8_t*>(live_indices.Data()) + from,
                            index_bytes - from);
                dynamic_index_upload_bytes += index_bytes - from;
                if (mesh->SharesGeometryUpdates()) model_data_upload_bytes += index_bytes - from;
            }
            // Bytes past what any write reached are still zero and may be written later under
            // the same revision, so they are not counted as held.
            held.revision = revision;
            held.bytes    = std::min(std::max(same ? held.bytes : std::size_t { 0 }, index_bytes),
                                     static_cast<std::size_t>(live_indices.WrittenBytes()));
        }
    }
    if (slot < uploaded_generation.size()) {
        uploaded_generation[slot] = generation;
    }
    return true;
}

void MetalRender::Impl::writeUniforms(Scene& scene, const ScenePassDescription& desc,
                                      PreparedPass& pass,
                                      const MetalShaderReflection& reflection, bool planes_active,
                                      uint8_t* destination)
{
    const auto* block = reflection.uniformBlock();
    if (block == nullptr || destination == nullptr) return;

    auto&       writes = planes_active ? pass.video_planes.uniform_writes : pass.uniform_writes;
    std::size_t cursor = 0;
    const auto  write  = [&](std::string_view name, std::span<const float> value) {
        if (cursor == writes.size()) writes.emplace_back();
        auto& slot = writes[cursor++];
        if (slot.name != name) {
            const auto* found = reflection.member(name);
            slot.name         = name;
            slot.present      = found != nullptr;
            slot.member       = found != nullptr ? *found : MetalUniformMember {};
            slot.bones        = name == G_BONES;
            slot.fold         = FoldsOnLeft(name) ? 1 : FoldsOnRight(name) ? 2 : 0;
        }
        if (! slot.present) return;
        const auto* member = &slot.member;

        // The fold is applied to every matrix that carries clip space, so a
        // change to either API's convention is honoured rather than ignored.
        std::array<float, 16> folded {};
        const float*          data  = value.data();
        std::size_t           count = value.size();
        if (count == 16 && slot.fold != 0) {
            linalg::Matrix4f matrix = linalg::Map<const linalg::Matrix4f>(value.data());
            const linalg::Matrix4f fold = MetalClipSpaceFold().cast<float>();
            matrix = slot.fold == 1 ? (fold * matrix).eval() : (matrix * fold).eval();
            std::memcpy(folded.data(), matrix.data(), sizeof(folded));
            data = folded.data();
        }

        const std::size_t bytes = count * sizeof(float);
        // A pose is one 4x4 matrix per bone, written element by element through
        // the reflected stride. A pose of a different length than the shader's
        // `g_Bones[N]`, or a stride it does not fit, has no correct placement:
        // the contiguous copy below would spill into whatever follows the
        // array, and drawing a truncated skeleton is not a fallback.
        if (slot.bones) {
            const std::size_t bone_bytes = 16 * sizeof(float);
            if (member->array_count == 0 || member->array_stride < bone_bytes ||
                bytes != member->array_count * bone_bytes) {
                if (uniform_error.empty()) {
                    uniform_error = "a puppet's bone count does not match its shader";
                }
                return;
            }
        }
        if (member->array_count > 0 && member->array_stride > 0 &&
            bytes % member->array_count == 0) {
            const std::size_t element_size = bytes / member->array_count;
            if (element_size > 0 && element_size <= member->array_stride) {
                for (std::size_t i = 0; i < member->array_count; ++i) {
                    const std::size_t at = member->offset + i * member->array_stride;
                    if (at + element_size > block->size) return;
                    std::memcpy(destination + at,
                                reinterpret_cast<const uint8_t*>(data) + i * element_size,
                                element_size);
                }
                return;
            }
        }
        const std::size_t copy = std::min<std::size_t>(bytes, block->size - member->offset);
        if (member->offset >= block->size) return;
        std::memcpy(destination + member->offset, data, copy);
    };

    auto* material = desc.node != nullptr && desc.node->Mesh() != nullptr
                         ? desc.node->Mesh()->MaterialForSlot(desc.material_slot)
                         : nullptr;
    if (material == nullptr) return;

    // Defaults first, then the author's constants, then this frame's values, so
    // a value that is both defaulted and animated ends up animated.
    if (material->customShader.shader != nullptr) {
        for (const auto& [name, value] : material->customShader.shader->default_uniforms) {
            write(name, value);
        }
    }
    for (const auto& [name, value] : material->customShader.constValues) write(name, value);

    // Before the value updater is consulted, because a scene without one still
    // must not sample planes through zeroed constants. Read from the frame the
    // decoder produced rather than from anything assumed: the same eight
    // numbers the pre-converted path's kernel is given, so the two cannot
    // disagree about range or matrix.
    if (planes_active && pass.video_planes.ready) {
        const auto planes = video.planes(desc.texture_keys[pass.video_planes.slot]);
        if (planes.valid()) {
            const std::array<float, 4> range {
                planes.params.y_offset,
                planes.params.y_scale,
                planes.params.chroma_offset,
                planes.params.chroma_scale,
            };
            const std::array<float, 4> matrix {
                planes.params.r_cr,
                planes.params.g_cb,
                planes.params.g_cr,
                planes.params.b_cb,
            };
            write(pass.video_planes.range_uniform, range);
            write(pass.video_planes.matrix_uniform, matrix);
            const auto& uv_transform = planes.display_transform.matrix;
            const auto& uv_offset = planes.display_transform.offset;
            write(pass.video_planes.uv_transform_uniform, uv_transform);
            write(pass.video_planes.uv_offset_uniform, uv_offset);
        }
    }

    auto* updater = scene.shaderValueUpdater.get();
    if (updater == nullptr) return;

    std::string original_camera;
    bool        restore_camera = false;
    if (! desc.camera_override.empty() && desc.node->Camera() != desc.camera_override) {
        original_camera = desc.node->Camera();
        desc.node->SetCamera(desc.camera_override);
        restore_camera = true;
    }
    // Effects retain their layer-local projection, but their scene-space inputs
    // (eye, effect matrices and compose backgrounds) use this phase's scene view.
    SceneCamera* original_active = scene.activeCamera;
    if (desc.reflection_pass && scene.reflection.camera)
        scene.activeCamera = scene.reflection.camera.get();
    updater->UpdateUniforms(desc.node, desc.material_slot, pass.sprites, std::cref(write));
    scene.activeCamera = original_active;
    if (restore_camera) desc.node->SetCamera(original_camera);

    // Last, so it overrides the parser's constant. The shared value updater
    // reports render-target sizes; a video slot's real size is the decoded
    // frame's, and a shader that taps neighbours at the placeholder's step
    // would sample the wrong texels. Read from the frame rather than from a
    // texture, because on the direct path there is no single colour image to
    // ask.
    for (std::size_t i = 0;
         i < desc.texture_keys.size() && i < WE_GLTEX_RESOLUTION_NAMES.size(); ++i) {
        const auto& key = desc.texture_keys[i];
        uint32_t width = 0, height = 0;
        if ((desc.light_cookie_slots & (1u << i)) != 0 && light_cookie_texture != nil) {
            width = static_cast<uint32_t>(light_cookie_texture.width);
            height = static_cast<uint32_t>(light_cookie_texture.height);
        } else {
            if (key.empty() || !video.owns(key) || !video.frameSize(key, &width, &height)) continue;
        }
        const std::array<float, 4> resolution {
            static_cast<float>(width), static_cast<float>(height),
            static_cast<float>(width), static_cast<float>(height),
        };
        write(WE_GLTEX_RESOLUTION_NAMES[i], resolution);
        if (width > 0 && height > 0) {
            const std::array<float, 4> texel {
                1.0f / static_cast<float>(width), 1.0f / static_cast<float>(height),
                static_cast<float>(width), static_cast<float>(height),
            };
            write(WE_GLTEX_TEXEL_NAMES[i], texel);
        }
    }

}

void MetalRender::Impl::computeDemandReasons(Scene& scene, rg::RenderGraph& graph)
{
    (void)graph;
    // Derived from this backend's OWN pass descriptions, not from the render
    // graph's pass objects, which this path never instantiates: walking the
    // graph would find nothing, concluded nothing was dynamic, and
    // reported a provably-still scene — which would let on-demand updating stop
    // the clock on an animating wallpaper. An empty answer is the dangerous
    // answer here, so every path that cannot account for a pass adds
    // `UnknownInput` instead of contributing silence.
    uint32_t reasons              = 0;
    bool     saw_shader_pass      = false;
    bool     saw_parallax_pass    = false;
    bool     understood_every_pass = true;

    const auto* updater       = scene.shaderValueUpdater.get();
    const auto* runtime_images =
        dynamic_cast<const RuntimeImageSource*>(scene.imageParser.get());

    for (std::size_t index = 0; index < descriptions.size(); ++index) {
        const auto& desc = descriptions[index];
        switch (desc.kind) {
        case MetalPassKind::CustomShader: {
            saw_shader_pass = true;
            // Reflection captured at InitUniforms, never a search of shader
            // text. A material with no updater reports every kind, so an
            // untracked pass cannot look still by omission.
            const uint32_t varying =
                updater != nullptr
                    ? updater->FrameVaryingUniforms(desc.node, desc.material_slot,
                                                    desc.camera_override)
                    : frame_varying_uniform::kAll;
            if ((varying & (frame_varying_uniform::kTime | frame_varying_uniform::kDayTime)) != 0)
                reasons |= render::DynamicReason::TimeUniform;
            if ((varying & frame_varying_uniform::kAudio) != 0)
                reasons |= render::DynamicReason::AudioUniform;
            if ((varying & frame_varying_uniform::kParallax) != 0)
                saw_parallax_pass = true;
            if ((varying & (frame_varying_uniform::kPointer | frame_varying_uniform::kParallax)) !=
                0)
                reasons |= render::DynamicReason::PointerUniform;
            if ((varying & frame_varying_uniform::kBones) != 0)
                reasons |= render::DynamicReason::BoneUniform;

            if (runtime_images != nullptr) {
                for (const auto& texture : desc.texture_keys) {
                    if (texture.empty()) continue;
                    if (runtime_images->IsRuntimeImage(texture)) {
                        reasons |= render::DynamicReason::RuntimeImage;
                        break;
                    }
                }
                // A slot that may swap to a cover reads an image the runtime replaces.
                for (const auto& cover : desc.cover_keys) {
                    if (! cover.empty()) reasons |= render::DynamicReason::RuntimeImage;
                }
            }
            // A sheet with more than one frame and a mesh the runtime rewrites
            // both change the picture without any uniform this reflection
            // names. Reported here so on-demand updating keeps the clock
            // running for them -- the reuse cache answers a different question
            // about the same two inputs and is not driven by this.
            if (index < prepared.size()) {
                for (const auto& [slot, sprite] : prepared[index].sprites) {
                    (void)slot;
                    if (sprite.numFrames() > 1) {
                        reasons |= render::DynamicReason::AnimatedSprite;
                        break;
                    }
                }
            }
            if (desc.node != nullptr && desc.node->Mesh() != nullptr &&
                desc.node->Mesh()->Dynamic()) {
                reasons |= desc.node->Mesh()->UpdatesOnEvent()
                               ? render::DynamicReason::EventMesh
                               : render::DynamicReason::DynamicMesh;
            }
            break;
        }
        case MetalPassKind::Copy:
        case MetalPassKind::Clear:
        case MetalPassKind::Virtual: break;
        case MetalPassKind::Unsupported: understood_every_pass = false; break;
        }
    }

    // A target the frame reads before it writes it hands each frame's result
    // to the next: a trail keeps fading and an accumulation keeps converging
    // with nothing else changing, so the clock has to keep running for it.
    for (const auto& [name, target] : scene.renderTargets) {
        if (target.carriesPreviousFrame && targets.contains(name)) {
            if (!execution_order.empty() && std::string_view(name).starts_with(WE_IMAGE_LAYER_COMPOSITE_PREFIX)) continue;
            reasons |= render::DynamicReason::Feedback;
            break;
        }
    }

    // A clear-only scene is fully understood and does not need an idle clock.
    const bool only_clear = std::all_of(descriptions.begin(), descriptions.end(),
        [](const auto& pass) { return pass.kind == MetalPassKind::Clear; });
    if ((!saw_shader_pass && !only_clear) || !understood_every_pass) {
        reasons |= render::DynamicReason::UnknownInput;
    }
    demand_reasons    = reasons;
    has_parallax_pass = saw_parallax_pass;
}

/// Decides which copies this backend can reduce, by the shared
/// `CopyElision` rule rather than a second one.
///
/// The rule is not relaxed for Metal: a copy that resamples, that generates the
/// destination's mip chain, or whose destination anything else writes or reads
/// first, still runs. Round 8 turned unequal copies into real resampling passes,
/// and `copy_compatible` is exactly what keeps those out of the alias case --
/// a name is never what decides.
void MetalRender::Impl::planCopyElision(Scene& scene)
{
    copy_elision.assign(descriptions.size(), render::CopyElision::None);
    target_aliases.clear();
    elided_copies = 0;
    if (! render::SceneOptimizationEnabled()) return;

    const auto mip_levels = [&scene](const std::string& key) -> uint32_t {
        const auto* target = scene.FindRenderTarget(key);
        return target != nullptr ? std::max<uint32_t>(1, target->mipmap_level) : 1u;
    };

    std::vector<render::ElisionPassDesc> elision;
    elision.reserve(descriptions.size() + 1);
    for (std::size_t position = 0; position < descriptions.size(); ++position) {
        const auto& desc = descriptions[passAt(position)];
        render::ElisionPassDesc entry;
        switch (desc.kind) {
        case MetalPassKind::Copy: {
            entry.kind   = render::ElisionPassDesc::Kind::Copy;
            entry.writes = desc.target_key;
            entry.reads  = { desc.source_key };
            const auto* source = scene.FindRenderTarget(desc.source_key);
            const auto* target = scene.FindRenderTarget(desc.target_key);
            entry.copy_compatible = desc.source_width == desc.target_width &&
                                    desc.source_height == desc.target_height &&
                                    mip_levels(desc.source_key) == mip_levels(desc.target_key) &&
                                    source != nullptr && target != nullptr &&
                                    source->format == target->format;
            entry.copy_generates_mipmaps = desc.generate_mipmaps;
            break;
        }
        case MetalPassKind::Clear:
            entry.kind   = render::ElisionPassDesc::Kind::Clear;
            entry.writes = desc.target_key;
            break;
        case MetalPassKind::CustomShader:
            entry.kind   = render::ElisionPassDesc::Kind::Custom;
            entry.writes = desc.target_key;
            for (const auto& key : desc.texture_keys) {
                if (! key.empty()) entry.reads.push_back(key);
            }
            break;
        case MetalPassKind::Virtual:
        case MetalPassKind::Unsupported: entry.kind = render::ElisionPassDesc::Kind::Custom; break;
        }
        elision.push_back(std::move(entry));
    }
    // The composition draw, and the poster that re-composes from the same
    // image, both read the scene's output. Without this entry a scene whose
    // last step is a copy into the output would look like a copy nobody wants.
    elision.push_back(render::ElisionPassDesc {
        .kind  = render::ElisionPassDesc::Kind::Present,
        .reads = { scene.ResolveRenderTargetName(SpecTex_Default) },
    });

    const auto plan = render::PlanCopyElision(elision);
    for (std::size_t position = 0; position < descriptions.size() && position < plan.size(); ++position) {
        const auto i = passAt(position);
        if (descriptions[i].kind != MetalPassKind::Copy) continue;
        if (plan[position] == render::CopyElision::None) continue;
        if (plan[position] == render::CopyElision::Alias && !execution_order.empty() &&
            (!ownerLocalTarget(descriptions[i].source_key, descriptions[i].sort_owner) ||
             !ownerLocalTarget(descriptions[i].target_key, descriptions[i].sort_owner))) continue;
        copy_elision[i] = plan[position];
        ++elided_copies;
        if (plan[position] == render::CopyElision::Alias) {
            target_aliases[descriptions[i].target_key] = descriptions[i].source_key;
        }
    }
    render::RecordElidedCopies(elided_copies);
}

/// Builds the target table this backend reuses pixels from.
///
/// Called after the targets exist, because "may be reused" also depends on the
/// texture actually being one this renderer keeps: nothing here is pooled, and
/// an aliased destination shares its source's image, so pinning is the budget
/// decision alone.
/// Resolves an alias chain to the key that is not itself an alias.
///
/// The walk is bounded by the number of aliases, so a cycle the planner could
/// never produce still cannot hang a frame.
static std::string ResolveAliasRoot(const std::unordered_map<std::string, std::string>& aliases,
                                    const std::string&                                  key)
{
    std::string root = key;
    for (std::size_t step = 0; step <= aliases.size(); ++step) {
        const auto next = aliases.find(root);
        if (next == aliases.end()) break;
        root = next->second;
    }
    return root;
}

bool MetalRender::Impl::applySceneOptimizationSetting(Scene& scene, id<MTLCommandBuffer> command)
{
    const bool enabled = render::SceneOptimizationEnabled();
    if (enabled == optimization_applied) return true;
    // Targets are reallocated and cleared in this frame's own command buffer,
    // so the frame after a change always composes and presents.
    present_gate.Invalidate();
    if (! graph_ready) {
        optimization_applied = enabled;
        return true;
    }
    AUTO_DELETER(vram_gauge, [this]() { refreshRenderTargetBytesGauge(); });

    // The whole plan, not just the flag: the copy plan decides which targets
    // exist at all, so turning the setting back on with only `enabled = true`
    // would leave elided copies unexecuted and aliased images unallocated.
    // A stale copy-trade source gets its image back first, ahead of this frame, and an image a
    // left-out clear left as it was gets that clear.
    settleCopyTrades(command);
    settleHiddenClears(command);
    releasePooledTrades();
    releaseSceneOptimization();
    planCopyElision(scene);

    // Targets first. A destination the plan has just folded onto its source
    // gives up its own image; one the plan no longer folds gets a fresh image
    // and starts from a defined state rather than from whatever the driver
    // last left there.
    std::vector<std::pair<id<MTLTexture>, MTLClearColor>> cleared;
    const auto required = ReferencedRenderTargets(scene, descriptions);
    for (const auto& [name, target] : scene.renderTargets) {
        if (! required.contains(name)) continue;
        if (target.width <= 0 || target.height <= 0) continue;
        if (target_aliases.count(name) != 0) {
            const auto root  = ResolveAliasRoot(target_aliases, target_aliases.at(name));
            const auto found = targets.find(root);
            if (found == targets.end()) continue;
            targets[name] = found->second;
            owned_targets.erase(name);
            continue;
        }
        if (owned_targets.count(name) != 0 && targets.count(name) != 0) continue;

        id<MTLTexture> texture = newSceneTarget(name, target);
        if (texture == nil) return fail("a render target could not be reallocated");
        targets[name] = texture;
        owned_targets.insert(name);
        cleared.emplace_back(texture, SceneTargetInitialClear(scene, name));
    }

    // Encoded into this frame's own command buffer, ahead of every pass in it.
    // Nothing waits on the GPU for a setting change.
    for (const auto& [texture, color] : cleared) {
        MTLRenderPassDescriptor* descriptor = [MTLRenderPassDescriptor renderPassDescriptor];
        AttachForClear(descriptor, texture, color);
        id<MTLRenderCommandEncoder> encoder =
            [command renderCommandEncoderWithDescriptor:descriptor];
        if (encoder == nil) return fail("a reallocated render target could not be cleared");
        if (GpuLabelsEnabled()) encoder.label = [@"clear new target " stringByAppendingString:texture.label ?: @""];
        [encoder endEncoding];
    }

    // Last, because reuse is decided over the targets that now exist. A fresh
    // table has rendered nothing, so the first frame after the change redraws
    // everything instead of trusting pixels an earlier plan produced.
    if (! prepareDepthTargets()) return false;
    refreshPassTargets(scene);
    compileStaticCache(scene);
    planFeedbackSwaps(scene);
    planPooledTrades(scene);
    planCopyTrades(scene);
    refreshPassTargets(scene);
    optimization_applied = enabled;
    return true;
}

void MetalRender::Impl::collapsePrivateEffectChains(
    const Scene& scene, std::vector<render::StaticPassDesc>& descs) const
{
    static const bool reuse_private_chains = [] {
        const char* value = std::getenv("WALLPAPER_MACHINE_PRIVATE_CHAIN_REUSE");
        return value == nullptr || std::string_view(value) != "0";
    }();
    if (!reuse_private_chains) return;
    const auto eligible = [&](std::size_t i) {
        const auto& pass = descriptions[i];
        const auto* target = scene.FindRenderTarget(pass.target_key);
        if (target == nullptr || !target->allowReuse) return false;
        if (target->carriesPreviousFrame || pass.target_key == scene_output_key) return false;
        if (prepared[i].unproduced_input || descs[i].dynamic_reasons != 0) return false;
        if (pass.samples != 1 || pass.depth_only) return false;
        return !pass.reads_scene_depth && pass_depths[i] == nil;
    };
    for (const auto& [first, last] : PrivateEffectChains(descriptions, eligible)) {
        const auto& a = descriptions[first].target_key;
        const auto& b = descriptions[first + 1].target_key;
        // Only the cache sees one logical target. Actual draws keep their attachments,
        // inputs and order. Every writer still contributes its full per-frame sample.
        for (std::size_t j = first; j <= last; ++j) {
            descs[j].target = descriptions[last].target_key;
            std::erase_if(descs[j].inputs, [&](const auto& input) { return input == a || input == b; });
        }
    }
}

void MetalRender::Impl::configureSceneOpeningReuse(std::vector<render::StaticPassDesc>& descs)
{
    if (!SceneOpeningReuseSwitch().load(std::memory_order_relaxed)) return;
    auto opening = SceneOpeningReaders(descriptions, scene_output_key);
    if (!opening) return;
    // A dynamic scene must replay its opening each frame. If the whole scene can be
    // retained, an independently invalidated reader would instead see the final image.
    const bool dynamic_scene = std::any_of(
        descs.begin() + opening->writer + 1, descs.end(), [&](const auto& pass) {
            return pass.target == scene_output_key && pass.dynamic_reasons != 0;
        });
    const auto writer = opening->writer;
    if (!dynamic_scene || !passClears(writer)) return;
    if (descs[writer].dynamic_reasons != 0 || prepared[writer].dynamic_mesh) return;
    if (!prepared[writer].reflection.active_texture_slots.empty() || pass_depths[writer] != nil) return;
    const auto reject_reader = [&](std::size_t i) {
        const auto& pass = descriptions[i];
        // Layer composites already have exclusive storage for graph rebuilds.
        // Restrict reuse to a fully initialized, single-sample colour image.
        if (!std::string_view(pass.target_key).starts_with(WE_IMAGE_LAYER_COMPOSITE_PREFIX)) return true;
        if (descs[i].dynamic_reasons != 0 || !passClears(i)) return true;
        if (pass.samples != 1 || pass.depth_only) return true;
        if (pass.reads_scene_depth || pass_depths[i] != nil) return true;
        const auto writers = std::count_if(descs.begin(), descs.end(), [&](const auto& w) {
            return w.target == pass.target_key;
        });
        return writers != 1 || std::erase(descs[i].inputs, scene_output_key) == 0;
    };
    std::erase_if(opening->readers, reject_reader);
    if (!opening->readers.empty()) scene_opening = std::move(opening);
}

void MetalRender::Impl::foldSceneOpeningSamples(const uint8_t* uniform_base)
{
    if (!scene_opening) return;
    const auto writer = scene_opening->writer;
    const auto& pass = prepared[writer];
    const auto& clear = descriptions[writer].clear_color;
    const bool draws = passDraws(writer);
    uint64_t opening_hash = render::StaticHashBytes(0xcbf29ce484222325ULL, clear.data(), sizeof(clear));
    opening_hash = render::StaticHashMix(opening_hash, draws);
    // Geometry is static for this graph. The clear, visibility and bytes bound to
    // the textureless draw describe the pixels its readers actually sampled.
    if (draws && pass.uniform_size != 0) {
        opening_hash = render::StaticHashBytes(opening_hash, uniform_base + pass.uniform_offset, pass.uniform_size);
    }
    for (auto reader : scene_opening->readers) {
        auto& sample = static_samples[reader];
        sample.hash = render::StaticHashMix(sample.hash, opening_hash);
    }
}

void MetalRender::Impl::compileStaticCache(Scene& scene)
{
    static_cache.Reset();
    scene_opening.reset();
    static_samples.clear();
    static_skip.assign(descriptions.size(), uint8_t { 0 });
    // Given back rather than forgotten: this runs again whenever the setting
    // changes, and a total that is only ever zeroed here would count the same
    // pixels into the process-wide budget once per change.
    if (static_pinned_bytes != 0) {
        render::AdjustSceneOptimizationPinnedBytes(-static_cast<int64_t>(static_pinned_bytes));
        static_pinned_bytes = 0;
    }
    optimization_compiled = false;
    video_reuse = VideoReuseSwitch().load(std::memory_order_relaxed);
    const bool audio_reuse    = AudioReuseSwitch().load(std::memory_order_relaxed);
    const bool parallax_reuse = ParallaxReuseSwitch().load(std::memory_order_relaxed);
    audio_sampled.assign(descriptions.size(), uint8_t { 0 });
    parallax_sampled.assign(descriptions.size(), uint8_t { 0 });
    if (! render::SceneOptimizationEnabled() && execution_order.empty()) return;

    const auto* updater = scene.shaderValueUpdater.get();
    const auto* runtime_images =
        dynamic_cast<const RuntimeImageSource*>(scene.imageParser.get());

    std::vector<render::StaticPassDesc> descs;
    descs.reserve(descriptions.size());
    // Scene depth is an attachment, not a separate graph pass. Its readers
    // follow the scene writers, and inherit those writers' varying inputs.
    uint32_t scene_depth_reasons = 0;
    for (std::size_t i = 0; i < descriptions.size(); ++i) {
        const auto& desc = descriptions[i];
        render::StaticPassDesc out;
        switch (desc.kind) {
        case MetalPassKind::Copy:
            // An elided copy executes nothing, so it is neither a writer of its
            // destination nor a reason for it to be redrawn.
            if (copy_elision[i] == render::CopyElision::None) {
                out.target = desc.target_key;
                out.inputs = { render::ResolveCopyAliasKey(target_aliases, desc.source_key) };
            }
            break;
        case MetalPassKind::Clear:
            // A clear is a writer like any other. Reusing a target while still
            // clearing it every frame is exactly how the pixels would be lost.
            out.target = desc.target_key;
            break;
        case MetalPassKind::CustomShader: {
            out.target = desc.target_key;
            for (const auto& key : desc.texture_keys) {
                if (key.empty()) continue;
                // Through the alias, never the name: a destination the copy
                // plan folded onto its source has no writer of its own, and a
                // read of the bare name would look like a read of something
                // nothing in this frame produces.
                out.inputs.push_back(render::ResolveCopyAliasKey(target_aliases, key));
            }
            uint32_t reasons = 0;
            const uint32_t varying =
                updater != nullptr
                    ? updater->FrameVaryingUniforms(desc.node, desc.material_slot,
                                                    desc.camera_override)
                    : frame_varying_uniform::kAll;
            if ((varying & (frame_varying_uniform::kTime | frame_varying_uniform::kDayTime)) != 0)
                reasons |= render::DynamicReason::TimeUniform;
            if ((varying & frame_varying_uniform::kAudio) != 0) {
                // The spectrum this frame's uniforms carry is folded into the
                // sample instead (`frameSample`), so the pass is redrawn exactly
                // when a band it reads changed. The scene clock does not depend
                // on this: `computeDemandReasons` still reports the audio.
                if (audio_reuse && updater != nullptr)
                    audio_sampled[i] = 1;
                else
                    reasons |= render::DynamicReason::AudioUniform;
            }
            if ((varying & frame_varying_uniform::kPointer) != 0)
                reasons |= render::DynamicReason::PointerUniform;
            if ((varying & frame_varying_uniform::kParallax) != 0) {
                // The parallax offset and `g_ParallaxPosition` this frame's uniforms
                // carry are folded into the sample instead (`frameSample`), so the
                // pass is redrawn exactly when its parallax state changed. The scene
                // clock does not depend on this: `computeDemandReasons` still reports
                // `PointerUniform` so pointer events wake an idle scene.
                if (parallax_reuse && updater != nullptr)
                    parallax_sampled[i] = 1;
                else
                    reasons |= render::DynamicReason::PointerUniform;
            }
            if ((varying & frame_varying_uniform::kBones) != 0)
                reasons |= render::DynamicReason::BoneUniform;
            for (const auto& key : desc.texture_keys) {
                if (key.empty()) continue;
                // A video's frame is folded into the pass's per-frame sample
                // instead (`frameSample`), so the pass is redrawn exactly when
                // it would sample another frame. The scene clock does not
                // depend on this: a playing video keeps it running through
                // `ShaderUpdateDemandReasons`.
                if (! video_reuse && video.owns(key)) reasons |= render::DynamicReason::VideoInput;
                if (runtime_images != nullptr && runtime_images->IsRuntimeImage(key))
                    reasons |= render::DynamicReason::RuntimeImage;
            }
            // A slot that may swap to a cover reads an image the runtime replaces.
            for (const auto& cover : desc.cover_keys) {
                if (! cover.empty()) reasons |= render::DynamicReason::RuntimeImage;
            }
            // A mesh the runtime rewrites every frame -- a particle system --
            // is never reusable. Its geometry is uploaded per frame and the
            // upload happens only for a pass that executes, so a skipped one
            // would draw last frame's vertices out of a buffer nobody filled.
            if (desc.node != nullptr && desc.node->Mesh() != nullptr &&
                desc.node->Mesh()->Dynamic()) {
                // Either bit costs this target its cacheability, which is the
                // only thing the reuse cache asks. Telling them apart matters
                // one level up, where the scene decides whether to keep the
                // clock.
                reasons |= desc.node->Mesh()->UpdatesOnEvent()
                               ? render::DynamicReason::EventMesh
                               : render::DynamicReason::DynamicMesh;
            }
            // Sprite sheets are deliberately absent: the frame this pass draws
            // is folded into its per-frame sample below, taken after the sprite
            // clock has advanced, so a sheet that is between frame changes is
            // reused and a sheet that changed frame is redrawn. The clock keeps
            // running either way, which is what stops a sprite scene from being
            // declared still.
            if (desc.scene_depth_attachment && desc.depth_write) scene_depth_reasons |= reasons;
            out.dynamic_reasons = desc.reads_scene_depth ? reasons | scene_depth_reasons : reasons;
            break;
        }
        case MetalPassKind::Virtual: break;
        case MetalPassKind::Unsupported:
            // Not reachable: an unsupported pass fails the graph rejection. If
            // it ever were, it must not be reusable.
            out.dynamic_reasons = static_cast<uint32_t>(render::DynamicReason::UnknownInput);
            break;
        }
        descs.push_back(std::move(out));
    }

    if (render::SceneOptimizationEnabled() && !scene.transparent_sorting) {
        collapsePrivateEffectChains(scene, descs);
        configureSceneOpeningReuse(descs);
    }
    static_cache.Compile(descs);
    if (!execution_order.empty()) static_cache.SetExecutionOrder(execution_order);
    static_samples.assign(descriptions.size(), render::StaticPassSample {});

    // What each sample folds besides the pass's own camera, decided from the uniforms its
    // program reads. A reflection pass draws through a camera that is swapped in for it.
    transform_inputs.assign(descriptions.size(), DrawTransformInputs {});
    if (LayerLocalSignaturesSwitch().load(std::memory_order_relaxed) && updater != nullptr) {
        for (std::size_t i = 0; i < descriptions.size() && i < prepared.size(); ++i) {
            const auto& desc = descriptions[i];
            if (desc.kind != MetalPassKind::CustomShader || desc.node == nullptr ||
                desc.reflection_pass)
                continue;
            const auto& reflection = prepared[i].reflection;
            transform_inputs[i] = updater->TransformInputs(
                desc.node, desc.material_slot, desc.camera_override,
                [&reflection](std::string_view name) { return reflection.readsMember(name); });
        }
    }

    pinned_target_keys.clear();
    std::unordered_map<const void*, uint32_t> keys_per_image;
    for (const auto& [key, texture] : targets) {
        (void)key;
        if (texture != nil) ++keys_per_image[(__bridge const void*)texture];
    }
    for (std::size_t i = 0; i < static_cache.TargetCount(); ++i) {
        if (!render::SceneOptimizationEnabled() || ! static_cache.TargetCacheable(i)) continue;
        const auto& key   = static_cache.TargetKey(i);
        const auto  found = targets.find(key);
        if (found == targets.end()) continue;
        // A shared image is redrawn by another target every frame, so the
        // pixels this one would keep are not there to keep.
        if (found->second == nil || keys_per_image[(__bridge const void*)found->second] > 1) {
            continue;
        }
        const auto* target = scene.FindRenderTarget(key);
        if (target == nullptr || target->width <= 0 || target->height <= 0) continue;
        uint64_t bytes = static_cast<uint64_t>(target->width) *
                         static_cast<uint64_t>(target->height) *
                         SceneTargetBytesPerPixel(target->format);
        if (found->second.mipmapLevelCount > 1) bytes += bytes / 3ULL;
        if (bytes == 0) continue;
        // Over budget the target simply re-renders; the frame is never blocked
        // and nothing grows without a bound.
        if (static_pinned_bytes + bytes > kStaticCacheBudgetBytes) continue;
        static_cache.SetTargetPinned(i, true, bytes);
        static_pinned_bytes += bytes;
        pinned_target_keys.insert(key);
    }
    if (static_pinned_bytes != 0) {
        render::AdjustSceneOptimizationPinnedBytes(static_cast<int64_t>(static_pinned_bytes));
    }
    optimization_compiled = true;
}

render::StaticPassSample MetalRender::Impl::frameSample(Scene& scene, std::size_t index) const
{
    render::StaticPassSample sample;
    const auto&              desc = descriptions[index];
    if (desc.kind != MetalPassKind::CustomShader) {
        sample.visible = desc.enabled;
        sample.hash = render::StaticHashMix(sample.hash, desc.enabled);
        if (desc.uses_scene_clear_color) {
            sample.hash = render::StaticHashBytes(0xcbf29ce484222325ULL,
                desc.clear_color.data(), sizeof(float) * desc.clear_color.size());
        }
        return sample;
    }
    sample.visible = desc.enabled && (desc.visibility_node == nullptr ||
                    desc.visibility_node->EffectiveVisible() ||
                    (desc.visibility_node->MustProduce() && ! desc.target_key.empty() &&
                     desc.target_key != wallpaper::SpecTex_Default));

    uint64_t hash = 0xcbf29ce484222325ULL;
    if (!execution_rank.empty()) {
        hash = render::StaticHashMix(hash, execution_rank[index]);
        hash = render::StaticHashMix(hash, static_cast<uint32_t>(desc.load_action));
        hash = render::StaticHashMix(hash, desc.samples);
    }
    if (desc.uses_scene_clear_color) {
        hash = render::StaticHashBytes(hash, desc.clear_color.data(), sizeof(float) * desc.clear_color.size());
    }
    // What of the scene's moving state this pass's uniforms are derived from. The variant that
    // samples a video's planes is another program, whose reads were never asked: everything.
    static const DrawTransformInputs kEveryInput {};
    const bool planes_drawn = index < video_plane_active.size() && video_plane_active[index] != 0;
    const DrawTransformInputs& inputs =
        index < transform_inputs.size() && ! planes_drawn ? transform_inputs[index] : kEveryInput;
    if (desc.node != nullptr) {
        if (inputs.node_transform) {
            // Idempotent, and the transform has to be current before it is
            // compared: a parent moved by a script updates lazily.
            desc.node->UpdateTrans();
            const auto model = desc.node->ModelTrans();
            hash = render::StaticHashBytes(hash, model.data(), sizeof(double) * 16);
            // Where the node is drawn, when that is not where its world matrix puts it: a
            // layer a screen anchor shifts, or a final card drawn through an override that
            // carries the shift.
            if (desc.node->HasRenderTransformOverride() || ! desc.node->DrawOffset().isZero()) {
                const auto drawn = desc.node->RenderTrans();
                hash = render::StaticHashBytes(hash, drawn.data(), sizeof(double) * 16);
            }
        }
        // An effect pass reading its layer's matrices reads the layer where it is drawn.
        if (inputs.owner != nullptr && inputs.owner != desc.node) {
            inputs.owner->UpdateTrans();
            const auto layer = inputs.owner->ModelTrans();
            hash = render::StaticHashBytes(hash, layer.data(), sizeof(double) * 16);
            const linalg::Vector3f offset = inputs.owner->DrawOffset();
            hash = render::StaticHashBytes(hash, offset.data(), sizeof(float) * 3);
        }
        if (auto* mesh = desc.node->Mesh(); mesh != nullptr) {
            hash = render::StaticHashMix(hash, mesh->DirtyGeneration());
            if (const auto* material = mesh->MaterialForSlot(desc.material_slot);
                material != nullptr) {
                for (const auto& [name, value] : material->customShader.constValues) {
                    hash = render::StaticHashBytes(hash, name.data(), name.size());
                    hash = render::StaticHashBytes(hash, value.data(),
                                                   value.size() * sizeof(float));
                }
            }
        }
        // Lights move, fade and switch without touching this node or material.
        if (const auto* updater = scene.shaderValueUpdater.get(); updater != nullptr) {
            hash = render::StaticHashMix(hash,
                                         updater->LightStateHash(desc.node, desc.material_slot));
            if (static_cache.HasDelayedInputs())
                hash = render::StaticHashMix(hash,
                    updater->PointerStateHash(desc.node, desc.material_slot, desc.camera_override));
            if (index < audio_sampled.size() && audio_sampled[index] != 0) {
                // The bands its uniforms were given this frame. A spectrum the
                // updater cannot vouch for is a new one every frame.
                const auto audio = updater->AudioStateHash(desc.node, desc.material_slot);
                hash = render::StaticHashMix(hash, audio.has_value() ? 1u : 2u);
                hash = render::StaticHashMix(hash, audio.value_or(audio_unknown_serial));
            }
            if (index < parallax_sampled.size() && parallax_sampled[index] != 0) {
                // The parallax position and model displacement its uniforms were given
                // this frame. A state the updater cannot vouch for is a new one every frame.
                SceneCamera* original_active = scene.activeCamera;
                if (desc.reflection_pass && scene.reflection.camera)
                    scene.activeCamera = scene.reflection.camera.get();
                const auto parallax = updater->ParallaxStateHash(
                    desc.node, desc.material_slot, desc.camera_override);
                scene.activeCamera = original_active;
                hash = render::StaticHashMix(hash, parallax.has_value() ? 1u : 2u);
                hash = render::StaticHashMix(hash, parallax.value_or(audio_unknown_serial));
            }
        }
    }

    hash = render::FoldPassCameras(hash, scene, desc.camera_override, desc.node,
                                   [this](const SceneCamera& camera) {
                                       for (const auto& [known, digest] : camera_digests) {
                                           if (known == &camera) return digest;
                                       }
                                       const auto digest = render::CameraSampleDigest(camera);
                                       camera_digests.emplace_back(&camera, digest);
                                       return digest;
                                   },
                                   inputs.active_camera);
    if (cookie_sources_ready && desc.light_cookie_slots != 0) {
        // Direct alias readers need this even when their program reads no light uniform.
        hash = render::StaticHashMix(hash, reinterpret_cast<uintptr_t>((__bridge void*)light_cookie_texture));
        hash = render::StaticHashMix(hash, reinterpret_cast<uintptr_t>((__bridge void*)light_cookie_sampler));
    }

    // What a replaceable image currently holds. Its geometry can be unchanged
    // while its pixels are not -- a clock redrawing the same number of glyphs,
    // a media thumbnail replaced by one of the same size -- and a target whose
    // only moving input is that image would otherwise be called unchanged and
    // keep showing the previous picture.
    if (! runtime_image_rings.empty()) {
        for (const auto& key : desc.texture_keys) {
            if (key.empty()) continue;
            const auto ring = runtime_image_rings.find(key);
            if (ring == runtime_image_rings.end()) continue;
            hash = render::StaticHashBytes(hash, key.data(), key.size());
            hash = render::StaticHashMix(hash, ring->second.version);
        }
        // A slot over a composite shows a cover from the moment one is published.
        for (std::size_t slot = 0; slot < desc.cover_keys.size(); ++slot) {
            const auto& key = desc.cover_keys[slot];
            if (key.empty()) continue;
            const auto ring = runtime_image_rings.find(key);
            if (ring == runtime_image_rings.end()) continue;
            hash = render::StaticHashBytes(hash, key.data(), key.size());
            hash = render::StaticHashMix(hash, ring->second.version);
            hash = render::StaticHashMix(hash, coverShown(desc, slot) ? 1u : 0u);
        }
    }

    // Which import of each video the pass samples, and whether it samples it
    // through its plane variant. Everything it reads of a video frame -- the
    // image or the planes, their colour constants and display transform, the
    // frame's size -- belongs to one import, so a frame shown again (a 30 fps
    // clip on a 60 Hz clock, a paused one) samples the same input, and every
    // import, a re-import for a changed demand included, is a new one.
    if (video_reuse && ! video.empty()) {
        bool samples_video = false;
        for (const auto& key : desc.texture_keys) {
            if (key.empty() || ! video.owns(key)) continue;
            samples_video = true;
            hash = render::StaticHashBytes(hash, key.data(), key.size());
            hash = render::StaticHashMix(hash, video.importSerial(key));
        }
        if (samples_video) {
            const bool planes = index < video_plane_active.size() && video_plane_active[index] != 0;
            hash = render::StaticHashMix(hash, planes ? 1u : 0u);
        }
    }

    // The sprite frame as it will actually be sampled, not its index: two
    // frames of one sheet differ by their rectangle and axes, and that is
    // exactly what reaches the shader.
    for (const auto& [slot, sprite] : prepared[index].sprites) {
        hash = render::StaticHashMix(hash, static_cast<uint64_t>(slot));
        if (sprite.numFrames() == 0) continue;
        const auto& frame = sprite.GetCurFrame();
        hash = render::StaticHashMix(hash, static_cast<uint64_t>(frame.imageId));
        const std::array<float, 9> rect { frame.x,        frame.y,        frame.width,
                                          frame.height,   frame.rate,     frame.xAxis[0],
                                          frame.xAxis[1], frame.yAxis[0], frame.yAxis[1] };
        hash = render::StaticHashBytes(hash, rect.data(), rect.size() * sizeof(float));
    }

    hash = render::StaticHashMix(hash, desc.target_width);
    hash = render::StaticHashMix(hash, desc.target_height);
    sample.hash = hash;
    return sample;
}

bool MetalRender::Impl::planStaticSkips(Scene& scene, const uint8_t* uniform_base)
{
    if (static_skip.size() != descriptions.size()) {
        static_skip.assign(descriptions.size(), uint8_t { 0 });
    }
    std::fill(static_skip.begin(), static_skip.end(), uint8_t { 0 });
    if (! optimization_compiled || (!render::SceneOptimizationEnabled() && !static_cache.HasDelayedInputs()) ||
        static_cache.TargetCount() == 0) {
        // Dropped, not merely unused. While reuse is off every target is
        // redrawn from whatever this frame's inputs are, and the table still
        // holds the signature that was current when it was switched off. If a
        // later frame's inputs happen to match that one -- a layer moved away
        // and back, a script writing a value it wrote before -- switching reuse
        // back on would call the target unchanged although the pixels behind it
        // came from a frame with different inputs.
        static_cache.InvalidateAll();
        return false;
    }
    // Reuse needs a target that is both cacheable and pinned, and nothing is
    // pinned when no target is cacheable or none fitted the budget at this
    // size. `Plan` can then only answer "execute every pass", and sampling and
    // hashing every pass to arrive there is work with no reachable result.
    if (static_pinned_bytes == 0 && !static_cache.HasDelayedInputs()) {
        static_cache.InvalidateAll();
        uint64_t executed = 0;
        for (const auto& desc : descriptions) {
            if (desc.kind != MetalPassKind::Virtual) ++executed;
        }
        render::RecordSceneOptimizationFrame(executed, 0);
        return false;
    }
    if (static_samples.size() != descriptions.size()) {
        static_samples.assign(descriptions.size(), render::StaticPassSample {});
    }
    camera_digests.clear();
    ++audio_unknown_serial;
    // Only the writers of a cacheable target fold into a signature; the rest
    // execute whatever their sample would say.
    // Keep the implicit depth producer in the existing signature traversal.
    // Otherwise a cached volume sees its sampled depth as an immutable import.
    uint64_t scene_depth_hash = 0xcbf29ce484222325ULL;
    for (std::size_t i = 0; i < descriptions.size(); ++i) {
        const auto& desc = descriptions[i];
        const bool writes_depth = desc.scene_depth_attachment && desc.depth_write;
        auto sample = static_cache.PassSampled(i) || writes_depth
            ? frameSample(scene, i) : render::StaticPassSample {};
        if (writes_depth) {
            scene_depth_hash = render::StaticHashMix(scene_depth_hash, sample.hash);
            scene_depth_hash = render::StaticHashMix(scene_depth_hash, sample.visible);
        }
        if (desc.reads_scene_depth) sample.hash = render::StaticHashMix(sample.hash, scene_depth_hash);
        static_samples[i] = sample;
    }
    foldSceneOpeningSamples(uniform_base);
    static_cache.Plan(static_samples, static_skip);

    uint64_t skipped  = 0;
    uint64_t executed = 0;
    for (std::size_t i = 0; i < descriptions.size(); ++i) {
        if (descriptions[i].kind == MetalPassKind::Virtual) continue;
        if (static_skip[i] != 0)
            ++skipped;
        else
            ++executed;
    }
    render::RecordSceneOptimizationFrame(executed, skipped);
    return skipped != 0;
}

bool MetalRender::Impl::compile(Scene& scene, rg::RenderGraph& graph)
{
    releaseGraph();
    AUTO_DELETER(vram_gauges, [this]() {
        refreshRenderTargetBytesGauge();
        refreshGeometryBufferBytesGauge();
    });
    // The videos and carried targets a rebuild set aside and this graph does not
    // take back are the ones it no longer uses: closed with the compile, however it ends.
    AUTO_DELETER(held_videos, [this]() {
        video.closeHeld();
        held_targets.clear();
        held_ms_targets.clear();
    });
    // The image parser decides how many levels of a texture to keep from the size of the
    // surface it ends up on; a display-sized scene has no surface of its own, so no cap.
    if (scene.imageParser != nullptr) {
        uint32_t cap_width  = 0;
        uint32_t cap_height = 0;
        if (! scene.display_sized) {
            cap_width  = output_width;
            cap_height = output_height;
        }
        scene.imageParser->SetTextureSurfaceSize(cap_width, cap_height);
    }

    // Which screen-sized targets the graph names decides the grid an SDR scene's window
    // keeps; known from the graph before anything is sized, so the window is planned once.
    raster_window_alignment =
        scene.hdr ? 0u : render::ScreenBoundWindowAlignment(scene, GraphRenderTargets(scene, graph));
    sdr_window_enabled = SdrRasterWindowEnabled();
    resolveTargetSizes(scene);
    if (scene.hdr && scene.runtime && scene.runtime->RefreshSceneGeneralPostProcesses()) {
        // Bloom's effective level count is a property of this physical raster.
        // A size/scale change may cross a level boundary; replace the graph
        // here, before lowering or allocating targets, using the existing lazy
        // post-process factory. No work is added to the steady-state frame.
        auto resized = sceneToRenderGraph(scene);
        if (!resized) return fail("the resized HDR scene produced no render graph");
        graph = std::move(*resized);
        resolveTargetSizes(scene);
    }
    if (auto reason = MetalGraphRejection(scene, graph); ! reason.empty()) {
        return fail(std::move(reason));
    }

    refreshDisplayOutput(scene);

    // Lowered before the targets are allocated: a copy's destination may be a
    // name only the graph knows, and lowering is what declares it.
    std::string error;
    if (! BuildScenePassDescriptions(
            scene, graph, descriptions,
            ScenePassBuildOptions {
                .error      = &error,
                .tile_reads = render::SceneOptimizationEnabled() &&
                              ProgrammableBlendingSwitch().load(std::memory_order_relaxed),
            })) {
        return fail(std::move(error));
    }

    selectSampleCounts(scene);
    compileDrawOrder(scene);

    // Before the targets are allocated: an aliased copy destination must not
    // get an image of its own, and which copies survive decides what the reuse
    // analysis below sees.
    planCopyElision(scene);

    if (! prepareTargets(scene)) return false;
    if (! prepareDepthTargets()) return false;

    for (std::size_t i = 0; i < descriptions.size(); ++i) {
        if (descriptions[i].kind != MetalPassKind::Copy) continue;
        const auto target = targets.find(descriptions[i].target_key);
        // An elided copy has no image of its own yet still needs its pipeline
        // built here: the setting can be switched back off while the scene
        // runs, and the copy would then execute in a frame that must not stop
        // to compile anything.
        if (target == targets.end()) {
            if (copy_elision[i] != render::CopyElision::None) continue;
            return fail("a copy step targets an image that does not exist");
        }
        if (! ensurePresentPipeline(target->second.pixelFormat)) return false;
    }

    // ---- images the runtime replaces, uploaded once here and refreshed at
    // every frame boundary from then on.
    collectRuntimeImageKeys(scene);
    refreshRuntimeImages(scene);

    // ---- video textures the scene's materials bind
    std::vector<std::string> video_keys;
    for (const auto& desc : descriptions) {
        for (const auto& key : desc.texture_keys) {
            if (key.empty()) continue;
            const auto found = scene.textures.find(key);
            if (found == scene.textures.end() || ! found->second.isVideo) continue;
            if (std::find(video_keys.begin(), video_keys.end(), key) == video_keys.end()) {
                video_keys.push_back(key);
            }
        }
    }
    video.configure(device);
    std::string video_error;
    if (! video.prepare(scene, video_keys, &video_error)) {
        // A video the native path cannot play is a whole-scene fallback, not a
        // layer quietly drawn without it.
        return fail(std::move(video_error));
    }
    video.setCounters(counters);
    video.setPaused(video_paused);
    video.setRate(video_rate);

    prepared.resize(descriptions.size());
    uint32_t uniform_cursor = 0;
    for (std::size_t i = 0; i < descriptions.size(); ++i) {
        auto& pass            = prepared[i];
        pass.kind             = descriptions[i].kind;
        pass.description_index = i;
        if (pass.kind != MetalPassKind::CustomShader) continue;
        if (! prepareDraw(scene, i, pass)) return false;
        // The ordinary program's block, and only that. The optional variant
        // brings its own storage when it arrives, because it arrives after this
        // ring has been cut and the offsets in it are already in use.
        const uint32_t reserved = pass.uniform_size;
        if (reserved > 0) {
            // Metal requires a 256-byte aligned buffer offset for constant
            // buffers on macOS.
            uniform_cursor       = (uniform_cursor + 255u) & ~255u;
            pass.uniform_offset  = uniform_cursor;
            uniform_cursor      += reserved;
        }
    }
    // After the passes are prepared: which ones depth-test is decided there.
    refreshPassTargets(scene);

    uniform_ring_size = std::max<uint32_t>(uniform_cursor, 256u);
    uniform_rings.clear();
    for (NSUInteger i = 0; i < kFramesInFlight; ++i) {
        id<MTLBuffer> buffer = [device newBufferWithLength:uniform_ring_size
                                                   options:MTLResourceStorageModeShared];
        if (buffer == nil) return fail("uniform storage could not be allocated");
        uniform_rings.push_back(buffer);
    }

    if (scene.shaderValueUpdater != nullptr) {
        // The raster extent, not the authored canvas: a half-scale raster has
        // half-scale texels, and a neighbour-tap effect that is told otherwise
        // samples at the wrong step.
        scene.shaderValueUpdater->SetScreenSize(static_cast<int32_t>(raster_width),
                                                static_cast<int32_t>(raster_height));
        scene.shaderValueUpdater->SetTexelSize(1.0f / static_cast<float>(raster_width),
                                               1.0f / static_cast<float>(raster_height));
    }

    computeDemandReasons(scene, graph);
    // After the passes are prepared, because what a video's consumers can use
    // is a property of the variants those passes ended up with.
    updateVideoDemand(MetalVideoPlaneSamplingEnabled());
    // Last: it reads the prepared passes' sprite maps and the allocated
    // targets, so both have to exist before a target can be called reusable.
    compileStaticCache(scene);
    shareTargetImages(scene);
    refreshPassTargets(scene);
    planFeedbackSwaps(scene);
    planPooledTrades(scene);
    planCopyTrades(scene);
    refreshPassTargets(scene);
    optimization_applied = render::SceneOptimizationEnabled();
    graph_ready = true;
    framing_scene = &scene;
    last_error.clear();
    return true;
}

void MetalRender::Impl::compileDrawOrder(Scene& scene)
{
    if (!scene.transparent_sorting && scene.layer_texture_sources.empty() &&
        !scene.reflection.requested) return;
    execution_order.resize(descriptions.size());
    execution_rank.resize(descriptions.size());
    for (std::size_t i = 0; i < descriptions.size(); ++i) execution_order[i] = execution_rank[i] = i;
    if (!scene.transparent_sorting) {
        refreshOrderedLoads(scene);
        return;
    }
    std::unordered_map<SceneNode*, std::size_t> groups;
    // Keep omitted contenders as zero-pass groups so their authored sorting slots survive.
    for (std::size_t i = 0; i < scene.transparent_order.size(); ++i) {
        const auto node = scene.transparent_order[i].lock();
        if (!node) continue;
        SceneNode* owner = node.get();
        while (owner->Name().empty() && owner->Parent()) owner = owner->Parent();
        const auto [found, inserted] = groups.try_emplace(owner, sorted_draws.size());
        if (!inserted) continue;
        const auto group = found->second;
        const auto kind = owner->TransparentSortKind();
        const int index = scene.runtime ? scene.runtime->LayerIndex(owner->Name()) : -1;
        sorted_draws.push_back({owner,
            index >= 0 ? static_cast<std::size_t>(index) : i, group,
            std::numeric_limits<float>::quiet_NaN(), kind != SceneNode::TransparentSort::Unmarked});
        sorted_owner_passes.emplace_back();
        sorted_owner_rank.push_back(group);
        sorting_history_slots.push_back(i);
        sorting_history.push_back(node);
    }
    if (scene.reflection.requested && scene.reflection_enabled)
        reflected_owner_passes.resize(sorted_draws.size());
    for (std::size_t i = 0; i < descriptions.size(); ++i) {
        const auto& desc = descriptions[i];
        if (!desc.sort_owner || desc.depth_only) continue;
        const auto found = groups.find(desc.sort_owner);
        if (found == groups.end()) continue;
        auto& passes = desc.reflection_pass ? reflected_owner_passes : sorted_owner_passes;
        auto& slots = desc.reflection_pass ? reflected_sorting_slots : sorting_slots;
        passes[found->second].push_back(i);
        slots.push_back(i);
    }
    for (auto& draw : sorted_draws)
        draw.owner->SetTransparentSortTracking(
            draw.owner->TransparentSortKind() == SceneNode::TransparentSort::Depth);
    sorted_scratch.resize(sorted_draws.size());
    refreshOrderedLoads(scene);
    refreshDrawOrder(scene);
}

bool MetalRender::Impl::ownerLocalTarget(const std::string& key, SceneNode* owner) const
{
    if (sorted_draws.empty()) return true;
    if (owner == nullptr) return false;
    for (const auto& desc : descriptions) {
        if (desc.target_key != key && desc.source_key != key &&
            std::find(desc.texture_keys.begin(), desc.texture_keys.end(), key) == desc.texture_keys.end())
            continue;
        if (desc.sort_owner != owner) return false;
    }
    return true;
}

void MetalRender::Impl::refreshOrderedLoads(Scene& scene)
{
    if (execution_order.empty()) return;
    const auto output = scene.ResolveRenderTargetName(SpecTex_Default);
    const auto reads = [](const ScenePassDescription& desc, const std::string& key) {
        return desc.source_key == key ||
            std::find(desc.texture_keys.begin(), desc.texture_keys.end(), key) != desc.texture_keys.end();
    };
    bool early_read = false;
    for (auto pass : execution_order) {
        const auto& desc = descriptions[pass];
        if (desc.conditional_scene_clear) continue;
        if (reads(desc, output)) { early_read = true; break; }
        if (desc.target_key == output && desc.kind != MetalPassKind::Virtual) break;
    }
    for (auto& desc : descriptions)
        if (desc.conditional_scene_clear) desc.enabled = early_read;
    struct State { bool written=false, transparent=false, single=false; };
    std::unordered_map<std::string, State> history;
    std::unordered_map<std::string, std::size_t> pending_mips;
    for (auto& desc : descriptions) desc.generate_mipmaps = false;
    for (auto pass : execution_order) {
        auto& desc = descriptions[pass];
        if (!desc.enabled) continue;
        const auto consume_mips = [&](const std::string& key) {
            const auto found = pending_mips.find(key);
            if (found == pending_mips.end()) return;
            descriptions[found->second].generate_mipmaps = true;
            pending_mips.erase(found);
        };
        if (!desc.source_key.empty()) consume_mips(desc.source_key);
        for (const auto& key : desc.texture_keys) consume_mips(key);
        if (desc.target_key.empty()) continue;
        auto& state = history[desc.target_key];
        const auto* target = scene.FindRenderTarget(desc.target_key);
        const auto ms = target_samples.find(desc.target_key);
        const auto samples = ms == target_samples.end() ? 1u : ms->second;
        const bool is_reflection = desc.target_key == kReflectionTarget;
        const bool is_output = desc.target_key == output || is_reflection;
        if (desc.kind == MetalPassKind::Clear) {
            state.written = true;
            state.transparent = !desc.uses_scene_clear_color && desc.clear_color[3] == 0;
            state.single = !is_output || samples <= 1;
            desc.samples = is_output ? samples : 1;
        } else if (desc.kind == MetalPassKind::Copy) {
            state = {true, false, true};
        } else if (desc.kind == MetalPassKind::CustomShader && !desc.depth_only) {
            const bool force = target && target->forceClear && !is_output;
            if (!state.written || force) {
                const bool clear = is_output ? scene.clearEnabled : target && (target->allowReuse || target->forceClear);
                // A scene with clearing disabled keeps its previous image, including beneath
                // partial or translucent draws. DontCare makes those reads undefined. A proven
                // full overwrite still takes the existing clear-on-overwrite path when encoded.
                const bool preserve = is_output && !scene.clearEnabled;
                desc.load_action = clear ? MetalLoadAction::Clear : preserve ? MetalLoadAction::Load : MetalLoadAction::DontCare;
                desc.samples = desc.force_single_sample ? 1 : samples;
            } else {
                desc.load_action = !is_output && state.transparent ? MetalLoadAction::Clear : MetalLoadAction::Load;
                desc.samples = desc.force_single_sample || state.single ? 1 : samples;
            }
            desc.uses_scene_clear_color = is_output && desc.load_action == MetalLoadAction::Clear;
            if (desc.uses_scene_clear_color)
                desc.clear_color = {scene.clearColor[0],scene.clearColor[1],scene.clearColor[2],1};
            state = {true, false, desc.samples == 1};
            if (pass < prepared.size() && !prepared[pass].sample_pipelines.empty()) {
                prepared[pass].pipeline = prepared[pass].sample_pipelines.at(desc.samples);
                if (prepared[pass].video_planes.ready)
                    prepared[pass].video_planes.pipeline = prepared[pass].video_planes.sample_pipelines.at(desc.samples);
            }
        }
        if (target && target->mipmap_level > 1) pending_mips[desc.target_key] = pass;
    }
    for (const auto& [key, pass] : pending_mips) descriptions[pass].generate_mipmaps = true;
}

void MetalRender::Impl::refreshDrawOrder(Scene& scene)
{
    if (sorted_draws.empty()) return;
    const linalg::Vector3f direction = scene.activeCamera
        ? scene.activeCamera->GetDirection().cast<float>() : linalg::Vector3f(0, 0, -1);
    const bool origin_changed = scene.sceneGraph && scene.sceneGraph->ConsumeTransparentOrderDirty();
    if (!origin_changed && sorting_direction_valid && sorting_direction == direction) return;
    sorting_direction = direction;
    sorting_direction_valid = true;
    bool keys_changed = false;
    for (auto& draw : sorted_draws) {
        (void)draw.owner->ConsumeTransparentOrderDirty();
        float depth = 0;
        if (draw.marked) {
            if (draw.owner->TransparentSortKind() == SceneNode::TransparentSort::Last)
                depth = -std::numeric_limits<float>::infinity();
            else {
                auto origin = scene.runtime ? scene.runtime->NodeSortingOrigin(*draw.owner)
                                            : draw.owner->Translate();
                if (!scene.runtime)
                    if (const auto raw = scene.sorting_origins.find(draw.owner);
                        raw != scene.sorting_origins.end()) origin = raw->second;
                depth = (origin.y() * direction.y() + origin.x() * direction.x()) +
                         origin.z() * direction.z();
            }
        }
        keys_changed = keys_changed || depth != draw.depth;
        draw.depth = depth;
    }
    if (!keys_changed) return;
    const auto earlier = [](const SortedDraw& a, const SortedDraw& b) {
        if (a.marked != b.marked) return !a.marked;
        if (!a.marked) return a.authored_order < b.authored_order;
        return a.depth > b.depth;
    };
    // Stable merge sort with storage reserved at compile: equal keys keep the
    // preceding draw order and a moving layer never allocates sorting scratch.
    const std::size_t count = sorted_draws.size();
    for (std::size_t width = 1; width < count; width *= 2) {
        for (std::size_t begin = 0; begin < count; begin += 2 * width) {
            const auto middle = std::min(begin + width, count);
            const auto end = std::min(begin + 2 * width, count);
            auto left = begin, right = middle, out = begin;
            while (left < middle || right < end) {
                if (left == middle || (right < end && earlier(sorted_draws[right], sorted_draws[left])))
                    sorted_scratch[out++] = sorted_draws[right++];
                else sorted_scratch[out++] = sorted_draws[left++];
            }
        }
        sorted_draws.swap(sorted_scratch);
    }
    bool changed = false;
    std::size_t slot = 0, owner_rank = 0;
    for (const auto& group : sorted_draws) {
        changed = changed || sorted_owner_rank[group.history] != owner_rank;
        sorted_owner_rank[group.history] = owner_rank++;
        for (const auto pass : sorted_owner_passes[group.history]) {
            const auto position = sorting_slots[slot++];
            changed = changed || execution_order[position] != pass;
            execution_order[position] = pass;
            execution_rank[pass] = position;
        }
    }
    // Ordinary sorted scenes have no reflection groups to allocate or walk.
    // When present, reflection keeps the same order in its separate prefix.
    if (!reflected_owner_passes.empty()) {
        std::size_t reflected_slot = 0;
        for (const auto& group : sorted_draws) {
            for (const auto pass : reflected_owner_passes[group.history]) {
                const auto position = reflected_sorting_slots[reflected_slot++];
                changed = changed || execution_order[position] != pass;
                execution_order[position] = pass;
                execution_rank[pass] = position;
            }
        }
    }
    if (!changed) return;
    SceneNode* previous_owner = nullptr;
    std::size_t history_at = 0;
    for (const auto& draw : sorted_draws) {
        if (draw.owner == previous_owner) continue;
        scene.transparent_order[sorting_history_slots[history_at++]] = sorting_history[draw.history];
        previous_owner = draw.owner;
    }
    refreshOrderedLoads(scene);
    if (graph_ready) {
        // Only CPU scheduling state changes. Target and pipeline objects remain
        // those prepared at compile; pooled releases use the new execution ranks.
        static_cache.SetExecutionOrder(execution_order);
        refreshPassTargets(scene);
        refreshTradeOrder();
    }
    present_gate.Invalidate();
}

bool MetalRender::Impl::resizeTargets(Scene& scene)
{
    if (! inited || ! graph_ready) return fail("there is no compiled graph to resize");
    AUTO_DELETER(vram_gauge, [this]() { refreshRenderTargetBytesGauge(); });

    // What belongs to the targets, as `releaseGraph` drops it. Nothing that the passes own
    // goes: those are the cost a rebuild repeats.
    poster.invalidate();
    releaseSceneOptimization();
    frame_drawn = false;
    present_gate.Invalidate();
    pending_target_clears.clear();
    targets.clear();
    ms_targets.clear();
    owned_targets.clear();
    depth_targets.clear();
    ms_depth_targets.clear();
    pass_targets.clear();
    pass_depths.clear();
    pass_reads_own_target.clear();
    scene_output_target = nil;
    scene_output_key.clear();
    feedback_swaps.clear();
    frame_swaps.clear();
    opening_copies.clear();
    pending_copy_trades.clear();
    copy_restores.clear();
    stale_at_frame_start.clear();
    pooled_trades.clear();
    pooled_copy_at.clear();
    pooled_release_at.clear();
    pooled_snapshot.clear();

    const bool was_windowed = raster_window.Framed();
    resolveTargetSizes(scene);
    // An SDR window that was or is drawn changes the raster that screen-space inputs
    // describe. Nothing else a resize answers changes the raster.
    if (scene.shaderValueUpdater != nullptr && (was_windowed || raster_window.Framed())) {
        scene.shaderValueUpdater->SetScreenSize(static_cast<int32_t>(raster_width),
                                                static_cast<int32_t>(raster_height));
        scene.shaderValueUpdater->SetTexelSize(1.0f / static_cast<float>(raster_width),
                                               1.0f / static_cast<float>(raster_height));
    }
    // A changed HDR chain needs the caller's normal graph-rebuild path rather
    // than reusing descriptions whose level nodes were just retired.
    if (scene.hdr && scene.runtime && scene.runtime->RefreshSceneGeneralPostProcesses()) return false;

    // The only sizes a lowered step holds: the extents of the images it reads and writes.
    const auto extent = [&scene](const std::string& key, uint32_t& width, uint32_t& height) {
        const auto* target = scene.FindRenderTarget(key);
        if (target == nullptr || target->width <= 0 || target->height <= 0) return;
        width  = static_cast<uint32_t>(target->width);
        height = static_cast<uint32_t>(target->height);
    };
    for (auto& desc : descriptions) {
        if (! desc.target_key.empty()) extent(desc.target_key, desc.target_width, desc.target_height);
        if (desc.kind == MetalPassKind::Copy && ! desc.source_key.empty()) {
            extent(desc.source_key, desc.source_width, desc.source_height);
        }
    }

    planCopyElision(scene);
    defer_target_clears = true;
    const bool allocated = prepareTargets(scene) && prepareDepthTargets();
    defer_target_clears = false;
    if (! allocated) return false;

    for (std::size_t i = 0; i < descriptions.size(); ++i) {
        if (descriptions[i].kind != MetalPassKind::Copy) continue;
        const auto target = targets.find(descriptions[i].target_key);
        if (target == targets.end()) {
            if (copy_elision[i] != render::CopyElision::None) continue;
            return fail("a copy step targets an image that does not exist");
        }
        if (! ensurePresentPipeline(target->second.pixelFormat)) return false;
    }
    refreshPassTargets(scene);

    compileStaticCache(scene);
    shareTargetImages(scene);
    refreshPassTargets(scene);
    planFeedbackSwaps(scene);
    planPooledTrades(scene);
    planCopyTrades(scene);
    refreshPassTargets(scene);

    // Every image the frame will touch starts from a defined state, as a compile leaves
    // it: cleared in the next frame's command buffer, ahead of its passes.
    std::unordered_set<const void*> seen;
    for (const auto* table : { &targets, &ms_targets }) for (const auto& [name, texture] : *table) {
        if (texture != nil && seen.insert((__bridge const void*)texture).second) {
            pending_target_clears.emplace_back(texture, SceneTargetInitialClear(scene, name));
        }
    }
    optimization_applied = render::SceneOptimizationEnabled();
    last_error.clear();
    return true;
}

WallpaperScalingLayout MetalRender::Impl::scalingLayout(const Scene& scene, uint32_t width,
                                                        uint32_t height) const
{
    const double scale_factor = NormalizeScaleFactor(display_scale_factor);
    const auto   source_extent =
        render::ResolveSceneSourceExtent(scene, { std::max(1u, width), std::max(1u, height) });
    const uint32_t logical_width = std::max(
        1u, static_cast<uint32_t>(std::lround(static_cast<double>(width) / scale_factor)));
    const uint32_t logical_height = std::max(
        1u, static_cast<uint32_t>(std::lround(static_cast<double>(height) / scale_factor)));
    return ComputeWallpaperScalingLayout(scaling_mode, source_extent.width, source_extent.height,
                                         logical_width, logical_height, scale_factor,
                                         scaling_factor, framing.pan_x, framing.pan_y);
}

bool MetalRender::Impl::usesDisplayFraming(const Scene& scene) const
{
    return scene.hdr && !scene.display_sized && scene.resolution == SceneResolution::Display &&
           ! WallpaperScalingModeHasBlurredBackdrop(scaling_mode);
}

bool MetalRender::Impl::sdrRasterWindowApplies(const Scene& scene) const
{
    // A blurred backdrop samples the whole raster for its bands. A zoom below 1
    // shows more of the canvas with every step, so it keeps the whole raster rather than
    // sizing the targets again on each one. MetalFX would upscale the window on another grid
    // than the whole raster's, and its filter reads across the window's edge: an upscaled
    // scene keeps the whole raster too.
    return sdr_window_enabled && ! scene.hdr && ! scene.display_sized &&
           scene.resolution == SceneResolution::Display &&
           ! WallpaperScalingModeHasBlurredBackdrop(scaling_mode) && scaling_factor >= 1.0 &&
           ! (MetalUpscalingEnabled() && render::ResolveSceneRenderScale(scene) < 1.0) &&
           output_width > 0 && output_height > 0;
}

std::pair<render::RasterAxisPlacement, render::RasterAxisPlacement>
MetalRender::Impl::coverPlacement(const Scene& scene, double zoom) const
{
    const double scale_factor = NormalizeScaleFactor(display_scale_factor);
    const auto   source =
        render::ResolveSceneSourceExtent(scene, { std::max(1u, output_width), std::max(1u, output_height) });
    const auto logical = [scale_factor](uint32_t pixels) {
        return std::max(1u, static_cast<uint32_t>(
                                std::lround(static_cast<double>(pixels) / scale_factor)));
    };
    const auto layout = ComputeWallpaperScalingLayout(
        scaling_mode, source.width, source.height, logical(output_width), logical(output_height),
        scale_factor, zoom, framing.pan_x, framing.pan_y);
    double x = layout.viewport_px.x;
    // A flipped composition reads the raster right to left: what it shows of it is what an
    // unflipped one shows with the viewport mirrored about the output.
    if (horizontal_flip)
        x = static_cast<double>(output_width) - layout.viewport_px.x - layout.viewport_px.width;
    return {
        render::RasterAxisPlacement { .origin = x,
                                      .extent = static_cast<double>(layout.viewport_px.width),
                                      .output = output_width },
        render::RasterAxisPlacement { .origin = static_cast<double>(layout.viewport_px.y),
                                      .extent = static_cast<double>(layout.viewport_px.height),
                                      .output = output_height },
    };
}

render::SceneRasterWindow MetalRender::Impl::planRasterWindow(
    const Scene& scene, const Extent2D& fallback, const render::SceneRasterSurface& surface) const
{
    if (! sdrRasterWindowApplies(scene) || raster_window_alignment == 0) return {};
    bool capped = false;
    const Extent2D cover = render::ResolveSceneCoverRaster(scene, fallback, surface, &capped);
    // A capped raster is not drawn at the pitch the composition lays it at.
    if (capped) return {};
    // Sized for a zoom of 1, which every larger zoom shows a part of, so the zoom slider
    // moves the window instead of resizing the targets. Off the centre, or once moved, it
    // leaves room for any position.
    const bool headroom = raster_window_headroom || framing.pan_x != 0.5 || framing.pan_y != 0.5;
    const auto [x, y] = coverPlacement(scene, 1.0);
    auto window = render::PlanSceneRasterWindow(cover, x, y, raster_window_alignment, headroom);
    if (! window.Framed()) return {};
    // Then put where the current zoom and position read it.
    const auto [zoomed_x, zoomed_y] = coverPlacement(scene, scaling_factor);
    if (! render::PlaceSceneRasterWindow(window, zoomed_x, zoomed_y, raster_window_alignment))
        return {};
    return window;
}

void MetalRender::Impl::refreshRasterFraming(Scene& scene)
{
    if (output_width == 0 || output_height == 0) return;
    std::array<double, 4> clip { 1.0, 1.0, 0.0, 0.0 };
    if (! scene.hdr && graph_ready) {
        // An SDR scene's window follows the layout while it still holds what the composition
        // reads; otherwise, or when the layout would frame an unframed scene, the targets are
        // sized again before the next draw. Until then the window stays where it was drawn.
        raster_window_applies = sdrRasterWindowApplies(scene);
        if (raster_window.Framed()) {
            auto       moved = raster_window;
            const auto [x, y] = coverPlacement(scene, scaling_factor);
            if (sdrRasterWindowApplies(scene) &&
                render::PlaceSceneRasterWindow(moved, x, y, raster_window_alignment)) {
                raster_window = moved;
            } else {
                raster_window_headroom =
                    raster_window_headroom || framing.pan_x != 0.5 || framing.pan_y != 0.5;
                raster_window_stale = true;
            }
        } else if (sdrRasterWindowApplies(scene) && raster_window_alignment != 0) {
            const Extent2D fallback { std::max<uint32_t>(1, output_width),
                                      std::max<uint32_t>(1, output_height) };
            if (planRasterWindow(scene, fallback,
                                 render::SceneRasterSurface {
                                     .display_scale_factor = NormalizeScaleFactor(display_scale_factor),
                                     .max_dimension        = MaxTextureDimension(device) })
                    .Framed())
                raster_window_stale = true;
        }
    }
    if (scene.display_framed && raster_window.Framed()) {
        clip = render::SceneRasterWindowClip(raster_window);
    } else if (scene.display_framed) {
        auto layout = scalingLayout(scene, output_width, output_height);
        if (horizontal_flip)
            layout.viewport_px.x = static_cast<int32_t>(output_width) -
                                   layout.viewport_px.x - layout.viewport_px.width;
        const double width = output_width, height = output_height;
        clip = {
            layout.viewport_px.width / width, layout.viewport_px.height / height,
            (2.0 * layout.viewport_px.x + layout.viewport_px.width) / width - 1.0,
            1.0 - (2.0 * layout.viewport_px.y + layout.viewport_px.height) / height,
        };
    }
    if (scene.display_clip != clip || (scene.display_framed && scene.display_clip_generation == 0)) {
        scene.display_clip = clip;
        ++scene.display_clip_generation;
        if (scene.runtime) scene.runtime->RefreshPassthroughCardFraming();
        static_cache.InvalidateAll();
    }
}

// ---------------------------------------------------------------------------

MetalRender::MetalRender(): pImpl(std::make_unique<Impl>()) {}

uint32_t MetalRender::SelectSampleCountForDevice(uint32_t requested)
{
    if (requested <= 1) return 1;
    @autoreleasepool {
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        if (device == nil) return 1;
        uint32_t supported = 1;
        for (const uint32_t count : { 2u, 4u, 8u }) {
            if (count <= requested && [device supportsTextureSampleCount:count]) supported |= count;
        }
        return SelectSceneSampleCount(requested, supported);
    }
}
MetalRender::~MetalRender() { destroy(); }

bool MetalRender::init(const MetalRenderInitInfo& info)
{
    @autoreleasepool {
        if (info.metal_layer == nullptr) return pImpl->fail("no Metal layer was provided");
        CAMetalLayer* layer = (__bridge CAMetalLayer*)info.metal_layer;
        if (! [layer isKindOfClass:[CAMetalLayer class]]) {
            return pImpl->fail("the wallpaper window has no Metal layer");
        }

        id<MTLDevice> device = layer.device;
        if (device == nil) {
            device = MTLCreateSystemDefaultDevice();
            if (device == nil) return pImpl->fail("this machine has no Metal device");
            layer.device = device;
        }

        pImpl->device = device;
        pImpl->layer  = layer;
        pImpl->display_characteristics = info.display_characteristics;
        pImpl->display_hdr_output_allowed = info.display_hdr_output_allowed;
        pImpl->display_id = info.display_id;
        pImpl->display_changed = info.redraw_callback;
        pImpl->queue  = [device newCommandQueue];
        if (pImpl->queue == nil) return pImpl->fail("a Metal command queue could not be created");

        pImpl->drawable_format = layer.pixelFormat != MTLPixelFormatInvalid
                                     ? layer.pixelFormat
                                     : MTLPixelFormatBGRA8Unorm;
        layer.framebufferOnly  = YES;
        pImpl->output_width    = info.width;
        pImpl->output_height   = info.height;
        pImpl->display_scale_factor = NormalizeScaleFactor(info.display_scale_factor);
        if (pImpl->inflight == nullptr) {
            pImpl->inflight = dispatch_semaphore_create(kFramesInFlight);
        }
        if (! pImpl->buildPresentation()) return false;
        pImpl->poster.configure(device, info.wants_poster, info.poster_ready);
        pImpl->publishEdrActiveGauge(layer.wantsExtendedDynamicRangeContent ? true : false);
        pImpl->inited = true;
        pImpl->last_error.clear();
        return true;
    }
}

void MetalRender::destroy()
{
    if (pImpl == nullptr) return;
    @autoreleasepool {
        // Also drain a partially initialized backend; releasing a surface clears `inited`.
        pImpl->drainQueue();
        pImpl->releaseGraph();
        pImpl->video.closeHeld();
        pImpl->releasePresentation();
        pImpl->backdrop.release();
        pImpl->upscaler.release();
        pImpl->syncAuxRenderTargetBytes();
        pImpl->present_pipelines.clear();
        pImpl->queue  = nil;
        pImpl->device = nil;
        pImpl->inited = false;
        // The drained frames may still report their presentation later; the
        // counters they would count into can be destroyed once this returns.
        pImpl->present_feedback->Detach();
        pImpl->present_feedback_armed = false;
    }
}

bool MetalRender::inited() const { return pImpl->inited; }

bool MetalRender::releaseSurface()
{
    @autoreleasepool {
        pImpl->drainQueue();
        pImpl->releasePresentation();
        // The compiled graph survives a surface release, so the reuse table
        // would too. Its verdict is about pixels that were composed for the
        // surface just given up; the next surface may differ in size, scale or
        // format, and a stale "unchanged" would show the old one.
        pImpl->static_cache.InvalidateAll();
        pImpl->inited = false;
        return true;
    }
}

bool MetalRender::resetSurface(const MetalRenderInitInfo& info)
{
    // Keeps the compiled graph: only presentation-scoped state is rebuilt.
    const bool had_graph = pImpl->graph_ready;
    @autoreleasepool {
        if (info.metal_layer == nullptr) return pImpl->fail("no Metal layer was provided");
        CAMetalLayer* layer = (__bridge CAMetalLayer*)info.metal_layer;
        if (! [layer isKindOfClass:[CAMetalLayer class]]) {
            return pImpl->fail("the wallpaper window has no Metal layer");
        }
        if (layer.device == nil) layer.device = pImpl->device;
        pImpl->display_output.reset();
        pImpl->layer           = layer;
        pImpl->display_characteristics = info.display_characteristics;
        pImpl->display_hdr_output_allowed = info.display_hdr_output_allowed;
        pImpl->display_id = info.display_id;
        pImpl->display_changed = info.redraw_callback;
        pImpl->drawable_format = layer.pixelFormat != MTLPixelFormatInvalid
                                     ? layer.pixelFormat
                                     : MTLPixelFormatBGRA8Unorm;
        pImpl->output_width         = info.width;
        pImpl->output_height        = info.height;
        pImpl->display_scale_factor = NormalizeScaleFactor(info.display_scale_factor);
        if (! pImpl->buildPresentation()) return false;
        pImpl->poster.configure(pImpl->device, info.wants_poster, info.poster_ready);
        pImpl->publishEdrActiveGauge(layer.wantsExtendedDynamicRangeContent ? true : false);
        pImpl->static_cache.InvalidateAll();
        pImpl->inited     = true;
        pImpl->graph_ready = had_graph;
        return true;
    }
}

bool MetalRender::clearLastRenderGraph()
{
    @autoreleasepool {
        pImpl->held_targets.clear();
        pImpl->held_ms_targets.clear();
        pImpl->releaseGraph();
        pImpl->video.closeHeld();
        return true;
    }
}

bool MetalRender::clearLastRenderGraphForRebuild()
{
    @autoreleasepool {
        pImpl->video.hold();
        pImpl->holdTargetsForRebuild();
        pImpl->releaseGraph();
        return true;
    }
}

bool MetalRender::compileRenderGraph(Scene& scene, rg::RenderGraph& graph)
{
    if (! pImpl->inited) {
        // The compile a rebuild set its videos aside for is not going to happen, and
        // nothing else would close them.
        pImpl->video.closeHeld();
        pImpl->held_targets.clear();
        pImpl->held_ms_targets.clear();
        return pImpl->fail("the native renderer is not initialised");
    }
    @autoreleasepool {
        return pImpl->compile(scene, graph);
    }
}

void MetalRender::SetDisplayId(uint32_t identity) {
    if (!pImpl) return;
    pImpl->display_id=identity;
    if (pImpl->display_output) pImpl->display_output->SetDisplayId(identity);
}
void MetalRender::SetPresentHold(std::chrono::nanoseconds hold) {
    if (pImpl) pImpl->present_hold = hold > std::chrono::nanoseconds::zero()
                                         ? std::chrono::duration<double>(hold).count() : 0.0;
}
void MetalRender::RefreshDisplayOutput(Scene& scene) {
    if (pImpl && pImpl->inited) pImpl->refreshDisplayOutput(scene);
}

bool MetalRender::ResizeRenderTargets(Scene& scene)
{
    @autoreleasepool {
        return pImpl->resizeTargets(scene);
    }
}

bool MetalRender::ApplyRenderScale(Scene& scene, rg::RenderGraph& graph, double scale,
                                   SceneResolution resolution)
{
    // A guard, for a sharp reason: `compile` starts by releasing the graph, which drops every uploaded
    // image and sets every video aside for the new graph to take back. The host
    // pushes this as a live property to every open scene whenever the value
    // *might* have moved — on scene creation, and on each power-source change
    // while the battery profile is on — precisely so a quality control the user
    // drags does not reparse the project. Acting on an unchanged value would turn
    // every plug and unplug into exactly that.
    if (! std::isfinite(scale) || scale <= 0.0) return true;
    const double clamped = std::min(1.0, std::max(render::kMinRenderScale, scale));
    if (scene.render_scale == clamped && scene.resolution == resolution) return true;

    // A resolution that this scene has no canvas to apply to changes nothing
    // that is drawn, so it must not cost a perspective scene or a video its
    // compiled graph either.
    const bool resizes =
        scene.render_scale != clamped ||
        (scene.resolution != resolution && render::SceneResolutionAffectsRaster(scene));
    scene.render_scale = clamped;
    scene.resolution   = resolution;
    if (! resizes) return true;
    @autoreleasepool {
        pImpl->video.hold();
        return pImpl->compile(scene, graph);
    }
}

void MetalRender::UpdateCameraFillMode(Scene& scene, FillMode fillmode)
{
    render::ApplyCameraFillMode(scene, fillmode, pImpl->output_width, pImpl->output_height);
    // The camera moved: reuse signatures see it, but the gate must not let a
    // frame decided before that change stand in for one after it.
    pImpl->present_gate.Invalidate();
}

bool MetalRender::SetWallpaperScalingMode(WallpaperScalingMode mode)
{
    pImpl->scaling_mode = mode;
    pImpl->prepareBackdrop();
    pImpl->present_gate.Invalidate();
    if (pImpl->graph_ready && pImpl->framing_scene != nullptr) {
        auto& scene = *pImpl->framing_scene;
        // HDR framing is built into the graph; an SDR window is sized again by the next draw.
        if (scene.hdr && scene.display_framed != pImpl->usesDisplayFraming(scene)) return true;
        pImpl->refreshRasterFraming(scene);
    }
    return false;
}

void MetalRender::SetWallpaperScalingFactor(double factor)
{
    pImpl->scaling_factor = NormalizeScaleFactor(factor);
    if (pImpl->graph_ready && pImpl->framing_scene) pImpl->refreshRasterFraming(*pImpl->framing_scene);
    pImpl->present_gate.Invalidate();
}

void MetalRender::SetWallpaperFraming(const WallpaperFraming& framing)
{
    // Like the scaling factor: the frame after a pan must present, not be
    // skipped as a repeat of one decided before it.
    pImpl->framing = NormalizeWallpaperFraming(framing);
    if (pImpl->graph_ready && pImpl->framing_scene) pImpl->refreshRasterFraming(*pImpl->framing_scene);
    pImpl->present_gate.Invalidate();
}

void MetalRender::SetWallpaperHorizontalFlip(bool enabled)
{
    pImpl->horizontal_flip = enabled;
    if (pImpl->graph_ready && pImpl->framing_scene) pImpl->refreshRasterFraming(*pImpl->framing_scene);
    pImpl->present_gate.Invalidate();
}

void MetalRender::InvalidatePresentedFrame() { pImpl->present_gate.Invalidate(); }

void MetalRender::SetVideoPlaybackPaused(bool paused)
{
    pImpl->video_paused = paused;
    pImpl->video.setPaused(paused);
}

void MetalRender::SetVideoPlaybackRate(float rate)
{
    pImpl->video_rate = rate;
    pImpl->video.setRate(rate);
}

VideoFramePath MetalRender::VideoPath() const { return pImpl->reported_path.load(); }

uint32_t MetalRender::ShaderUpdateDemandReasons() const
{
    uint32_t reasons = pImpl->demand_reasons;
    // Asked now rather than latched at compile: pausing playback stops the
    // frames without rebuilding the graph, and a paused video must not keep
    // the clock running.
    if (pImpl->video.advancesOnItsOwn()) reasons |= render::DynamicReason::VideoInput;
    if (pImpl->static_cache.HasFeedbackCycles() || pImpl->static_cache.HasPendingDelayedInputs())
        reasons |= render::DynamicReason::Feedback;
    return reasons;
}

bool MetalRender::HasParallaxPasses() const { return pImpl->has_parallax_pass; }

void MetalRender::SetCounters(RendererCounters* counters)
{
    // A report still in flight must not reach the counters being replaced.
    pImpl->present_feedback->Detach();
    pImpl->present_feedback_armed = false;
    pImpl->counters = counters;
    pImpl->video.setCounters(counters);
    if (counters != nullptr) {
        counters->SetGauge(OWE_RC_RENDER_TARGET_BYTES,
                           pImpl->render_target_bytes_gauge.load(std::memory_order_relaxed));
        counters->SetGauge(OWE_RC_GEOMETRY_BUFFER_BYTES,
                           pImpl->geometry_buffer_bytes_gauge.load(std::memory_order_relaxed));
        const bool edr = pImpl->edr_active_gauge &&
                         pImpl->edr_active_gauge->load(std::memory_order_relaxed);
        counters->SetGauge(OWE_RC_EDR_ACTIVE, edr ? 1u : 0u);
    }
}

uint64_t MetalRender::RenderTargetBytes() const noexcept
{
    return pImpl != nullptr ? pImpl->render_target_bytes_gauge.load(std::memory_order_relaxed) : 0;
}

uint64_t MetalRender::GeometryBufferBytes() const noexcept
{
    return pImpl != nullptr ? pImpl->geometry_buffer_bytes_gauge.load(std::memory_order_relaxed) : 0;
}

bool MetalRender::SurfaceEDRActive() const noexcept
{
    return pImpl != nullptr && pImpl->edr_active_gauge &&
           pImpl->edr_active_gauge->load(std::memory_order_relaxed);
}

WallpaperCursorMapping MetalRender::CursorMapping(const Scene& scene) const
{
    if (! pImpl->inited) return {};
    if (pImpl->output_width == 0 || pImpl->output_height == 0) return {};
    const auto camera = scene.cameras.find("global");
    if (camera == scene.cameras.end() || camera->second == nullptr) return {};
    const auto position = camera->second->GetPosition();
    auto layout = pImpl->scalingLayout(scene, pImpl->output_width, pImpl->output_height);
    // The host mirrors the input about the window before mapping it. Match
    // the reflected pre-raster placement, so a pan is not mirrored twice.
    // An SDR window composes exactly as the whole raster does, so only HDR framing moves it.
    if (scene.display_framed && ! pImpl->raster_window.Framed() && pImpl->horizontal_flip)
        layout.viewport_px.x = static_cast<int32_t>(pImpl->output_width) -
                               layout.viewport_px.x - layout.viewport_px.width;
    return ComputeWallpaperCursorMapping(
        layout,
        position.x(), position.y(), camera->second->VisibleWidth(),
        camera->second->VisibleHeight());
}

const std::string& MetalRender::lastError() const { return pImpl->last_error; }

bool MetalRender::drawFrame(Scene& scene, bool* presented)
{
    if (presented != nullptr) *presented = false;
    if (! pImpl->inited || ! pImpl->graph_ready || pImpl->layer == nil) return false;
    // SDR display framing turned on or off, or MetalFX taking or leaving the upscale, since
    // the window was planned: plan it again, which marks it stale if the targets change.
    pImpl->sdr_window_enabled = SdrRasterWindowEnabled();
    if (! scene.hdr && pImpl->sdrRasterWindowApplies(scene) != pImpl->raster_window_applies)
        pImpl->refreshRasterFraming(scene);
    // A layout the SDR window no longer holds (or would now frame): the targets are sized
    // for it before anything is drawn, in place, as for a text card that grew. A resize that
    // fails is tried again on the next draw rather than left half done.
    if (pImpl->raster_window_stale && ! pImpl->resizeTargets(scene)) {
        pImpl->raster_window_stale = true;
        return false;
    }
    UpdateSceneReflection(scene);
    // The host calls FrameBegin before scripts tick. Shadow cameras must see the
    // resulting transforms in this draw, before the static-cache keys are read.
    if (scene.shadows.active() || pImpl->cookie_sources_ready || pImpl->cookie_projection_read) {
        UpdateSceneShadows(scene);
#ifdef WESCENE_BUILD_TESTS
        ++pImpl->light_feature_updates;
#endif
    }
    if (pImpl->cookie_sources_ready) pImpl->refreshLightCookie(scene);
    UpdateSceneVolumetrics(scene);

    // Simulation and all light updates are complete. Share their packed arrays across passes
    // and reuse-key reads, ending the scope on every early return and exception as well.
    struct UniformDrawScope {
        IShaderValueUpdater* updater;
        explicit UniformDrawScope(IShaderValueUpdater* value) : updater(value) {
            if (updater != nullptr) updater->BeginDraw();
        }
        ~UniformDrawScope() { if (updater != nullptr) updater->EndDraw(); }
    } uniform_scope(scene.shaderValueUpdater.get());

    @autoreleasepool {
        auto& impl = *pImpl;
        impl.refreshDrawOrder(scene);

        // Bounds how far the CPU may run ahead. Released by the completion
        // handler below, never by waiting on the command buffer. Taken before
        // the uniform writes, because they fill this frame's ring slot.
        dispatch_semaphore_wait(impl.inflight, DISPATCH_TIME_FOREVER);

        // The drawable is taken only after the passes are encoded, at the
        // point the composition needs it: a frame whose passes were all reused
        // and whose composition would be identical takes none at all.

        id<MTLCommandBuffer> command = [impl.queue commandBuffer];
        if (command == nil) {
            dispatch_semaphore_signal(impl.inflight);
            return impl.fail("a Metal command buffer could not be created");
        }
        const bool gpu_labels   = GpuLabelsEnabled();
        const bool split_passes = GpuLabelsSplitPasses();
        const auto pass_label = [&impl](std::size_t index) -> const std::string& {
            static const std::string none;
            return index < impl.pass_labels.size() ? impl.pass_labels[index] : none;
        };
        if (gpu_labels) {
            // The scene's own image and the surface it is composed onto.
            const CGSize   surface = impl.layer.drawableSize;
            id<MTLTexture> output  = impl.scene_output_target;
            command.label = GpuLabel(
                "scene frame " +
                (output != nil ? std::to_string(output.width) + "x" + std::to_string(output.height)
                               : std::string("?")) +
                " on " + std::to_string(static_cast<uint32_t>(surface.width)) + "x" +
                std::to_string(static_cast<uint32_t>(surface.height)));
        }

        // At the frame boundary, before anything else in this buffer: the copy
        // plan and the target table are what the setting really controls, and
        // both have to be in their new shape before any pass is encoded.
        if (! impl.applySceneOptimizationSetting(scene, command)) {
            dispatch_semaphore_signal(impl.inflight);
            return false;
        }

        // Targets a resize allocated since the last frame, cleared ahead of every pass in
        // this buffer: the queue runs them in order, so no pass reads one first.
        // A script's `executeMaterialFunction` clears join them (sub_1401EE3A0 clears at once,
        // during the script; the next frame is the first that can see it).
        bool effect_clears = false;
        for (const auto& clear : scene.pending_effect_clears) {
            const auto found = impl.targets.find(scene.ResolveRenderTargetName(clear.target));
            if (found == impl.targets.end() || found->second == nil) continue;
            impl.pending_target_clears.emplace_back(
                found->second, MTLClearColorMake(clear.color[0], clear.color[1], clear.color[2], clear.color[3]));
            effect_clears = true;
        }
        scene.pending_effect_clears.clear();
        // What a reused pass kept was drawn over buffers that now hold something else.
        if (effect_clears) impl.static_cache.InvalidateAll();
        for (const auto& [texture, color] : impl.pending_target_clears) {
            MTLRenderPassDescriptor* descriptor = [MTLRenderPassDescriptor renderPassDescriptor];
            AttachForClear(descriptor, texture, color);
            id<MTLRenderCommandEncoder> encoder =
                [command renderCommandEncoderWithDescriptor:descriptor];
            if (encoder == nil) {
                dispatch_semaphore_signal(impl.inflight);
                return impl.fail("a render target could not be cleared");
            }
            if (gpu_labels) encoder.label = [@"clear new target " stringByAppendingString:texture.label ?: @""];
            [encoder endEncoding];
        }

        // Before any pass samples one, and before the reuse plan reads their
        // versions: a text layer that re-rendered itself, or a media thumbnail
        // that arrived, has new pixels that this frame must see.
        impl.refreshRuntimeImages(scene);

        // Before anything is imported: what a video's consumers can use decides
        // whether a colour conversion is encoded for it at all, so a setting
        // that changed has to reach the import ahead of it rather than after.
        const bool planes_enabled = MetalVideoPlaneSamplingEnabled();
        // Ahead of the demand, because a variant adopted at this boundary
        // changes what its pass can consume. Nothing here compiles anything or
        // waits for a compile: it collects what finished and starts what is
        // now worth starting.
        const bool variants_changed = impl.pumpVideoPlaneVariants(scene, planes_enabled);
        if (planes_enabled != impl.video_planes_applied || variants_changed) {
            impl.updateVideoDemand(planes_enabled);
        }

        // Before any pass: a decoded frame taken here is the one every pass in
        // this command buffer samples, and its conversion is encoded ahead of
        // them. A failure here is a failed frame, not a black one drawn as if
        // it had succeeded.
        std::string video_error;
        if (! impl.video.beginFrame(scene, command, &video_error, &impl.video_imported)) {
            dispatch_semaphore_signal(impl.inflight);
            return impl.fail(std::move(video_error));
        }
        // After the import, because the frame's real pixel format is what
        // decides which of a material's two programs draws it.
        impl.selectVideoPlaneDraws(planes_enabled);

        id<MTLBuffer> uniforms = impl.uniform_rings[impl.frame_slot];
        auto*         uniform_base = static_cast<uint8_t*>(uniforms.contents);

        // Every visible draw writes its uniforms; which of them then leave their target as it
        // is follows from what they wrote (`markNoopDraws`, below).
        std::fill(impl.noop_draws.begin(), impl.noop_draws.end(), uint8_t { 0 });
        // `FrameBegin` is the host's, once per frame before it draws: it steps the parallax cursor's smoothing
        // by the frame time and places puppet attachments. Calling it here as
        // well stepped the smoothing twice per frame, so the parallax on this
        // backend chased the cursor twice as fast.
        for (std::size_t i = 0; i < impl.prepared.size(); ++i) {
            auto&       pass = impl.prepared[i];
            const auto& desc = impl.descriptions[i];
            // A pass that draws nothing this frame needs no uniforms: nothing
            // reads them, as for a hidden layer.
            if (! impl.passDraws(i)) continue;
            const bool planes_active =
                i < impl.video_plane_active.size() && impl.video_plane_active[i] != 0;
            const auto& reflection =
                planes_active ? pass.video_planes.reflection : pass.reflection;
            const uint32_t size =
                planes_active ? pass.video_planes.uniform_size : pass.uniform_size;
            if (size == 0) {
                if (!desc.depth_only && scene.shaderValueUpdater != nullptr)
                    scene.shaderValueUpdater->SceneDrawWithoutUniforms(
                        desc.node, desc.material_slot, desc.camera_override);
                continue;
            }
            uint8_t* destination = uniform_base + pass.uniform_offset;
            if (planes_active) {
                const std::size_t slot =
                    static_cast<std::size_t>(impl.frame_slot) % kFramesInFlight;
                if (slot >= pass.video_planes.uniform_ring.size()) continue;
                destination =
                    static_cast<uint8_t*>(pass.video_planes.uniform_ring[slot].contents);
            }
            impl.writeUniforms(scene, desc, pass, reflection, planes_active, destination);
        }
        if (scene.shaderValueUpdater != nullptr) scene.shaderValueUpdater->FrameEnd();
        if (! impl.uniform_error.empty()) {
            // Nothing has been encoded or recorded for this frame yet.
            dispatch_semaphore_signal(impl.inflight);
            return impl.fail(std::exchange(impl.uniform_error, {}));
        }
        // From here on `passDraws` leaves out a draw whose uniforms make it write nothing: the
        // geometry upload, the reuse plan's readers, the trades and the encoder all ask it.
        impl.markNoopDraws(uniform_base);

        // After the uniform pass, never before it: the sprite clock and the
        // node transforms advance in there, and a sample taken first would
        // describe the previous frame. Nothing above is conditional on the
        // plan, so a reused target still costs its scripts, its sprite step and
        // its uniform write -- only the drawing is removed.
        for (auto& desc : impl.descriptions) {
            if (desc.uses_scene_clear_color) {
                desc.clear_color = { scene.clearColor[0], scene.clearColor[1], scene.clearColor[2], 1.0f };
            }
        }
        impl.planStaticSkips(scene, uniform_base);
        // A frame that fails after the plan has already recorded this frame's
        // signatures must not leave those signatures behind: the next frame
        // would reuse a target the GPU never wrote.
        impl.frame_swaps.clear();
        impl.opening_copies.clear();
        impl.pending_copy_trades.clear();
        impl.stale_at_frame_start.clear();
        for (const auto& [position, index] : impl.copy_restores) {
            (void)position;
            if (impl.feedback_swaps[index].stale) impl.stale_at_frame_start.push_back(index);
        }
        // The images left-out clears left as they were, as the frame finds them; the clears this
        // buffer opened with have given theirs a colour of their own.
        impl.hidden_stale_at_frame_start = impl.hidden_stale;
        for (const auto& [texture, color] : impl.pending_target_clears) {
            (void)color;
            impl.forgetHiddenStale(texture);
        }
        impl.beginPooledTrades();
        impl.pooled_skipped.clear();
        const auto abandon_frame = [&impl, &scene](std::string message) {
            // Its command buffer never runs, so every texture still holds what
            // it held when the frame began, and every name has to point back at
            // it. A copy trade still waiting for its position has moved nothing,
            // and a source restored in it is as stale as it was.
            for (auto swap = impl.frame_swaps.rbegin(); swap != impl.frame_swaps.rend(); ++swap) {
                impl.tradeFeedbackTextures(*swap);
            }
            impl.abandonPooledTrades(scene);
            impl.frame_swaps.clear();
            impl.opening_copies.clear();
            impl.pending_copy_trades.clear();
            for (const auto& [position, index] : impl.copy_restores) {
                (void)position;
                impl.feedback_swaps[index].stale = false;
            }
            for (const auto index : impl.stale_at_frame_start) impl.feedback_swaps[index].stale = true;
            impl.hidden_stale = impl.hidden_stale_at_frame_start;
            impl.static_cache.InvalidateAll();
            dispatch_semaphore_signal(impl.inflight);
            return impl.fail(std::move(message));
        };

        const bool skip_empty_draws = EmptyDrawSkipSwitch().load(std::memory_order_relaxed);
        // This frame's simulated geometry, into the storage this frame owns.
        // The simulation itself belongs to the shared runtime and has already
        // run; nothing here emits, ages or kills a particle, and a pass whose
        // pixels are being reused needs no upload because a reused target's
        // writers never include a mesh the runtime rewrites.
        for (std::size_t i = 0; i < impl.prepared.size(); ++i) {
            auto& pass = impl.prepared[i];
            if (! pass.dynamic_mesh) continue;
            if (i < impl.static_skip.size() && impl.static_skip[i] != 0) continue;
            // Nothing reads this frame's slot of a pass that does not draw; the
            // next frame that draws it uploads whatever the mesh holds then.
            if (! impl.passDraws(i)) continue;
            std::string upload_error;
            if (! impl.uploadDynamicMesh(pass, impl.descriptions[i], &upload_error)) {
                return abandon_frame(std::move(upload_error));
            }
            // The counts have just been refreshed from the simulation, even on a ring-slot
            // cache hit. An empty reader needs neither its draw nor its framebuffer snapshot.
            impl.markEmptyDynamicDrawNoop(i, skip_empty_draws);
        }

        // Encodes the smaller levels of a mip-mapped target, once its last
        // writer before a reader has finished with level 0.
        const auto generate_mipmaps = [&command, &impl, gpu_labels, &pass_label](id<MTLTexture> texture,
                                                                                std::size_t index) {
            if (texture == nil || texture.mipmapLevelCount <= 1) return;
            id<MTLBlitCommandEncoder> blit = [command blitCommandEncoder];
            if (gpu_labels) blit.label = GpuLabel("mipmaps after " + pass_label(index));
            [blit generateMipmapsForTexture:texture];
            [blit endEncoding];
            ++impl.frame_encodes.blit_passes;
        };

        // Consecutive passes that render into one image share one render pass. Every render pass
        // stores its whole target and the next one loads it back, and at the
        // scene's size that memory traffic, not the draws, is what a frame of
        // many layers costs. A pass starts a new render pass when it renders
        // elsewhere, changes the depth attachment, samples its own target, or
        // clears a target something was already drawn into.
        struct OpenRenderPass
        {
            id<MTLRenderCommandEncoder> encoder { nil };
            id<MTLTexture>              target { nil };
            id<MTLTexture>              resolved { nil };
            id<MTLTexture>              depth { nil };
            /// The viewport (x, y, width, height in pixels) the encoder has set; all zero
            /// until a draw or the opening copy sets one.
            std::array<uint32_t, 4>     viewport {};
            bool                        flipped { false };
            bool                        began_with_clear { false };
            std::array<float, 4>        clear_color {};
            bool                        drew { false };
            // The state the previous draw left set. A draw in a shared render
            // pass inherits it, so each draw sets what differs, nil included.
            id<MTLRenderPipelineState>  pipeline { nil };
            id<MTLDepthStencilState>    depth_stencil { nil };
            MetalCullMode               cull_mode { kSceneCullMode };
            /// A new encoder starts with no depth bias.
            std::array<float, 2>        depth_bias {};
            /// The execution position of the last pass encoded into it.
            std::size_t                 last_position { 0 };
            /// Store actions left open (`MTLStoreActionUnknown`) until the render pass ends,
            /// when it is known whether anything reads the depth or the samples afterwards.
            bool                        depth_store_open { false };
            bool                        depth_resolves { false };
            bool                        multisample_store_open { false };
            /// With GPU labels on: the label of the pass that opened it and the passes that
            /// joined it, set once as the render pass ends.
            std::string                 label;
            std::vector<std::size_t>    joined;
        };
        OpenRenderPass open;
        const bool reuse_color_descriptor = ColorDescriptorReuseSwitch().load(std::memory_order_relaxed);
        MTLRenderPassDescriptor* color_descriptor = nil;
        const auto close_pass = [&open, &impl, gpu_labels]() {
            if (open.encoder != nil) {
                if (gpu_labels) {
                    open.encoder.label = GpuLabel(
                        open.joined.empty() ? open.label
                                            : GpuJoinedLabel(open.label, open.joined, impl.pass_short_labels));
                }
                if (open.depth_store_open) {
                    const bool keep = impl.depthNeededAfter(open.depth, open.last_position);
                    [open.encoder setDepthStoreAction:open.depth_resolves
                        ? (keep ? MTLStoreActionStoreAndMultisampleResolve : MTLStoreActionMultisampleResolve)
                        : (keep ? MTLStoreActionStore : MTLStoreActionDontCare)];
                    if (keep) ++impl.frame_encodes.stored_depth_attachments;
                }
                if (open.multisample_store_open) {
                    const bool keep = impl.multisampleNeededAfter(open.target, open.last_position);
                    [open.encoder setColorStoreAction:keep ? MTLStoreActionStoreAndMultisampleResolve
                                                           : MTLStoreActionMultisampleResolve
                                              atIndex:0];
                    if (keep) ++impl.frame_encodes.stored_multisample_attachments;
                }
                [open.encoder endEncoding];
            }
            open = OpenRenderPass {};
        };
        // Depth attachments already cleared this frame; a later render pass
        // that uses one again loads it.
        std::vector<id<MTLTexture>> depth_cleared;

        // A copy trade's two names exchange textures once the source's last reader has been
        // encoded. A render pass still open on either image would otherwise carry on under the
        // other name; and the source's next writer, if it loads, opens with the copy unless it
        // writes every texel.
        const auto trade_copy = [&impl, &open, &close_pass, uniform_base](std::size_t index) {
            auto&      swap   = impl.feedback_swaps[index];
            const auto source = impl.targets.find(swap.source_key);
            const auto copy   = impl.targets.find(swap.copy_key);
            if (source == impl.targets.end() || copy == impl.targets.end()) return;
            for (id<MTLTexture> image : { source->second, copy->second }) {
                if (open.encoder != nil && (open.target == image || open.resolved == image)) close_pass();
            }
            impl.tradeFeedbackTextures(index);
            impl.frame_swaps.push_back(index);
            swap.stale = swap.restores;
            if (swap.reader_in_frame && swap.prefix &&
                ! impl.passOverwritesTarget(swap.reader, source->second, uniform_base)) {
                impl.opening_copies.emplace_back(source->second, copy->second);
            }
        };
        const auto trade_copies_before = [&impl, &trade_copy](std::size_t position) {
            for (auto pending = impl.pending_copy_trades.begin(); pending != impl.pending_copy_trades.end();) {
                if (impl.feedback_swaps[*pending].trade_after >= position) {
                    ++pending;
                    continue;
                }
                trade_copy(*pending);
                pending = impl.pending_copy_trades.erase(pending);
            }
        };

        // A stale copy-trade source whose first pass this frame would not replace all of it is
        // copied back from the copy's name first, which holds what the source held when the
        // names traded: nothing has written that name since.
        std::size_t next_restore = 0;
        const auto restore_sources_at = [&](std::size_t position) {
            for (; next_restore < impl.copy_restores.size() && impl.copy_restores[next_restore].first <= position;
                 ++next_restore) {
                const auto index = impl.copy_restores[next_restore].second;
                auto&      swap  = impl.feedback_swaps[index];
                if (impl.copy_restores[next_restore].first != position || ! swap.stale) continue;
                swap.stale = false;
                if (impl.copyTradeWriterReplaces(index, uniform_base)) continue;
                const auto source = impl.targets.find(swap.source_key);
                const auto copy   = impl.targets.find(swap.copy_key);
                if (source == impl.targets.end() || copy == impl.targets.end()) continue;
                close_pass();
                id<MTLBlitCommandEncoder> blit = [command blitCommandEncoder];
                [blit copyFromTexture:copy->second
                          sourceSlice:0
                          sourceLevel:0
                            toTexture:source->second
                     destinationSlice:0
                     destinationLevel:0
                           sliceCount:1
                           levelCount:1];
                [blit endEncoding];
                ++impl.frame_encodes.blit_passes;
                impl.frame_encodes.copied_bytes += ImageLevelBytes(source->second);
            }
        };

        impl.frame_encodes = {};
        for (std::size_t position = 0; position < impl.prepared.size(); ++position) {
            const std::size_t i = impl.execution_order.empty() ? position : impl.execution_order[position];
            auto&       pass = impl.prepared[i];
            const auto& desc = impl.descriptions[i];
            if (! impl.pending_copy_trades.empty()) trade_copies_before(position);
            if (! impl.copy_restores.empty()) restore_sources_at(position);
            if (pass.fetch_reader) impl.prepared[*pass.fetch_reader].fetch_active = false;
            if (!desc.enabled) continue;
            // A pooled copy whose last reader has been encoded gives its image
            // back. Any later use of it is a copy step, which ends the open
            // render pass first, and the GPU runs this command buffer in order.
            if (position < impl.pooled_release_at.size()) {
                for (const auto& [g, k] : impl.pooled_release_at[position]) {
                    // A copy left out this frame took no image to give back.
                    if (! impl.pooled_skipped.empty() &&
                        std::find(impl.pooled_skipped.begin(), impl.pooled_skipped.end(), std::pair { g, k }) !=
                            impl.pooled_skipped.end()) {
                        continue;
                    }
                    auto& group = impl.pooled_trades[static_cast<std::size_t>(g)];
                    group.free.push_back(*group.copies[static_cast<std::size_t>(k)].slot);
                }
            }
            // A reused target is left exactly as the last frame wrote it. No
            // encoder is created for a skipped pass, because creating one would
            // apply its load action -- a clear would erase the pixels the plan
            // just decided to keep -- and its mip levels are already the ones
            // that belong to those pixels.
            if (i < impl.static_skip.size() && impl.static_skip[i] != 0) continue;
            id<MTLTexture> target = i < impl.pass_targets.size() ? impl.pass_targets[i] : nil;
            if (target == nil) continue;

            if (pass.kind == MetalPassKind::Copy) {
                if (impl.activateFramebufferFetch(i, target, uniform_base)) continue;
                // A copy the plan removed produces nothing: either its result
                // has no consumer, or the destination now shares the source's
                // texture and a byte-for-byte duplicate would change nothing.
                if (i < impl.copy_elision.size() &&
                    impl.copy_elision[i] != render::CopyElision::None) {
                    continue;
                }
                const auto source = impl.targets.find(desc.source_key);
                if (source == impl.targets.end()) continue;
                // A copy for draws none of which draws this frame: what it would leave is read
                // by nothing before the next frame's copy replaces it.
                if (impl.hiddenCopyUnread(i)) {
                    if (i < impl.pooled_copy_at.size() && impl.pooled_copy_at[i].first >= 0)
                        impl.pooled_skipped.push_back(impl.pooled_copy_at[i]);
                    ++impl.frame_encodes.skipped_copies;
                    continue;
                }
                // A copy trade whose source's next writer replaces it this frame (or the next
                // frame's first pass on it does) runs nothing here; the names trade after the
                // source's last reader. Otherwise the copy is made below.
                if (i < impl.feedback_swaps.size() && impl.feedback_swaps[i].valid &&
                    impl.feedback_swaps[i].deferred && impl.copyTradeWriterRenders(i)) {
                    ++impl.frame_encodes.traded_copies;
                    if (impl.feedback_swaps[i].trade_after <= position) trade_copy(i);
                    else impl.pending_copy_trades.push_back(i);
                    continue;
                }
                close_pass();
                if (i < impl.pooled_copy_at.size() && impl.pooled_copy_at[i].first >= 0) {
                    auto& group =
                        impl.pooled_trades[static_cast<std::size_t>(impl.pooled_copy_at[i].first)];
                    auto& copy = group.copies[static_cast<std::size_t>(impl.pooled_copy_at[i].second)];
                    if (group.free.empty()) return abandon_frame("a pooled copy found no free image");
                    id<MTLTexture> next = group.free.back();
                    group.free.pop_back();
                    id<MTLTexture> image = *group.source_slot;
                    ++impl.pooled_moves;
                    if (impl.feedbackReaderRenders(i)) {
                        // Traded: the copy's name takes the image as it stands
                        // and the source carries on in a free one, which its
                        // reader fills first when it loads.
                        *copy.slot         = image;
                        *group.source_slot = next;
                        ++impl.frame_encodes.traded_copies;
                        for (const auto k : group.source_passes) impl.pass_targets[k] = next;
                        if (group.source_key == impl.scene_output_key) {
                            impl.scene_output_target = next;
                        }
                        // A reader that writes every texel needs none of the image first.
                        if (impl.feedback_swaps[i].prefix &&
                            ! impl.passOverwritesTarget(impl.feedback_swaps[i].reader, next, uniform_base)) {
                            impl.opening_copies.emplace_back(next, image);
                        }
                    } else {
                        // Nothing redraws the source before it is read again,
                        // so the copy is made into a free image.
                        *copy.slot          = next;
                        impl.pass_targets[i] = next;
                        id<MTLBlitCommandEncoder> blit = [command blitCommandEncoder];
                        if (gpu_labels) blit.label = GpuLabel("pooled " + pass_label(i));
                        [blit copyFromTexture:image
                                  sourceSlice:0
                                  sourceLevel:0
                                    toTexture:next
                             destinationSlice:0
                             destinationLevel:0
                                   sliceCount:1
                                   levelCount:1];
                        [blit endEncoding];
                        ++impl.frame_encodes.blit_passes;
                        impl.frame_encodes.copied_bytes += ImageLevelBytes(next);
                    }
                    continue;
                }
                if (i < impl.feedback_swaps.size() && impl.feedback_swaps[i].valid &&
                    ! impl.feedback_swaps[i].deferred && impl.feedbackReaderRenders(i)) {
                    // The copy's name takes the image as it stands; the source's
                    // name takes the texture the copy would have been made in,
                    // which the reader fills first.
                    id<MTLTexture> image = source->second;
                    impl.tradeFeedbackTextures(i);
                    impl.frame_swaps.push_back(i);
                    ++impl.frame_encodes.traded_copies;
                    if (impl.feedback_swaps[i].prefix &&
                        ! impl.passOverwritesTarget(impl.feedback_swaps[i].reader, target, uniform_base)) {
                        impl.opening_copies.emplace_back(target, image);
                    }
                    continue;
                }
                const bool identical = source->second.width == target.width &&
                                       source->second.height == target.height &&
                                       source->second.pixelFormat == target.pixelFormat;
                impl.forgetHiddenStale(target);
                if (identical) {
                    id<MTLBlitCommandEncoder> blit = [command blitCommandEncoder];
                    if (gpu_labels) blit.label = GpuLabel(pass_label(i));
                    [blit copyFromTexture:source->second
                              sourceSlice:0
                              sourceLevel:0
                                toTexture:target
                         destinationSlice:0
                         destinationLevel:0
                               sliceCount:1
                               levelCount:1];
                    [blit endEncoding];
                    ++impl.frame_encodes.blit_passes;
                    impl.frame_encodes.copied_bytes += ImageLevelBytes(target);
                } else if (impl.encodeScaledCopy(command, source->second, target,
                                                 gpu_labels ? GpuLabel("scaled " + pass_label(i)) : nil)) {
                    ++impl.frame_encodes.render_passes;
                    impl.frame_encodes.copied_bytes += ImageLevelBytes(target);
                    if (target == impl.scene_output_target) {
                        ++impl.frame_encodes.scene_output_passes;
                    }
                } else {
                    // Skipping it would leave the destination holding the
                    // previous frame while the graph says it was refreshed.
                    return abandon_frame("an effect image could not be resampled");
                }
                if (desc.generate_mipmaps) generate_mipmaps(target, i);
                continue;
            }

            // A step whose layer is hidden draws nothing, but a clear it
            // carries still applies, so the next writer starts from the state
            // the graph decided. Without one it needs no render pass at all,
            // and the target keeps what the passes before it left there.
            const bool draws  = impl.passDraws(i);
            const bool clears = impl.passClears(i);
            if (i < impl.noop_draws.size() && impl.noop_draws[i] != 0) ++impl.frame_encodes.noop_draws;
            if (! draws && ! clears) {
                if (desc.generate_mipmaps) {
                    close_pass();
                    generate_mipmaps(target, i);
                }
                continue;
            }
            // A clear only passes that draw nothing this frame would read: the image keeps what
            // it holds, which nothing reads before a pass clears it again, and is given the
            // clear's colour should it be carried into another plan first.
            if (! draws && clears && impl.hiddenClearUnread(i)) {
                const auto& c = desc.clear_color;
                impl.forgetHiddenStale(target);
                impl.hidden_stale.emplace_back(target, MTLClearColorMake(c[0], c[1], c[2], c[3]));
                ++impl.frame_encodes.skipped_clears;
                continue;
            }

            id<MTLTexture> attachment = target;
            if (desc.samples > 1) {
                const auto ms = impl.ms_targets.find(desc.target_key);
                if (ms == impl.ms_targets.end()) return abandon_frame("a multisampled pass lost its attachment");
                attachment = ms->second;
            }
            id<MTLTexture> depth = i < impl.pass_depths.size() ? impl.pass_depths[i] : nil;
            const bool     joins =
                open.encoder != nil && open.target == attachment && open.resolved == target && open.depth == depth &&
                impl.pass_reads_own_target[i] == 0 && ! split_passes &&
                (! clears ||
                 (! open.drew && open.began_with_clear && open.clear_color == desc.clear_color));
            if (! joins) {
                close_pass();
                impl.forgetHiddenStale(target);
                // Every texel is written by the copy that opens it, so there is
                // nothing to load.
                id<MTLTexture> opening = nil;
                for (auto owed = impl.opening_copies.begin(); owed != impl.opening_copies.end();
                     ++owed) {
                    if (owed->first != target) continue;
                    opening = owed->second;
                    impl.opening_copies.erase(owed);
                    break;
                }
                // A feedback trade changes the resolve image, not the MS samples already
                // held by this target. Loading those samples keeps their coverage intact.
                const bool opens_with_copy = opening != nil && desc.samples == 1;
                // A draw proven to write every texel of its target makes what the target held
                // irrelevant: the render pass opens with a clear, which costs no memory traffic,
                // instead of loading the whole image. Transparent black rather than "don't care",
                // so even a wrong proof would draw the same picture every time. The pass's own
                // load action stays what the graph decided, for everything else that reads it.
                const bool overwrites = ! opens_with_copy && ! desc.depth_only &&
                                        desc.load_action == MetalLoadAction::Load &&
                                        impl.passOverwritesTarget(i, attachment, uniform_base);
                const bool defer_stores = AttachmentStoreElisionSwitch().load(std::memory_order_relaxed);
                // Metal snapshots the descriptor when the encoder is created. A single
                // color attachment has no resolve/depth state to carry between uses.
                MTLRenderPassDescriptor* descriptor =
                    AcquireRenderPassDescriptor(reuse_color_descriptor, &color_descriptor, desc, depth);
                auto* color = descriptor.colorAttachments[0];
                if (desc.depth_only) {
                    // A shadow caster: its target is the depth attachment, no colour.
                    descriptor.depthAttachment.texture     = target;
                    descriptor.depthAttachment.loadAction  = static_cast<MTLLoadAction>(desc.load_action);
                    descriptor.depthAttachment.storeAction = MTLStoreActionStore;
                    descriptor.depthAttachment.clearDepth  = desc.clear_depth;
                } else {
                    color.texture    = attachment;
                    color.loadAction =
                        opens_with_copy ? MTLLoadActionDontCare
                        : overwrites    ? MTLLoadActionClear
                                        : static_cast<MTLLoadAction>(desc.load_action);
                    // The resolved image is always stored: a later pass, the presentation blit
                    // or a poster capture reads this target after the pass ends. The samples
                    // of a multisampled one only while something reads them again, which is
                    // known when the render pass ends.
                    if (desc.samples > 1) {
                        color.storeAction =
                            defer_stores ? MTLStoreActionUnknown : MTLStoreActionStoreAndMultisampleResolve;
                        color.resolveTexture = target;
                        open.multisample_store_open = defer_stores;
                        if (! defer_stores) ++impl.frame_encodes.stored_multisample_attachments;
                    } else {
                        color.storeAction = MTLStoreActionStore;
                    }
                    const auto& clear = overwrites ? std::array<float, 4> {} : desc.clear_color;
                    color.clearColor =
                        MTLClearColorMake(clear[0], clear[1], clear[2], clear[3]);
                }
                if (color.loadAction == MTLLoadActionLoad ||
                    (desc.depth_only && descriptor.depthAttachment.loadAction == MTLLoadActionLoad)) {
                    id<MTLTexture> loaded = desc.depth_only ? target : attachment;
                    ++impl.frame_encodes.loaded_passes;
                    impl.frame_encodes.loaded_bytes += uint64_t(loaded.width) * loaded.height *
                                                       loaded.sampleCount * TexelBytes(loaded.pixelFormat);
                }
                if (depth != nil) {
                    const bool first = std::find(depth_cleared.begin(), depth_cleared.end(),
                                                 depth) == depth_cleared.end();
                    if (first) depth_cleared.push_back(depth);
                    descriptor.depthAttachment.texture     = depth;
                    descriptor.depthAttachment.loadAction  =
                        first ? MTLLoadActionClear : MTLLoadActionLoad;
                    descriptor.depthAttachment.clearDepth  = 1.0;
                    const bool resolves = desc.samples > 1 && desc.target_key == std::string(SpecTex_Default) &&
                                          impl.targets.contains("_rt_volumetricsBack");
                    if (resolves) {
                        descriptor.depthAttachment.resolveTexture = impl.targets.at("_rt_volumetricsBack");
                        descriptor.depthAttachment.depthResolveFilter = MTLMultisampleDepthResolveFilterMin;
                    }
                    // Each frame's first render pass on a depth attachment clears it, so its
                    // contents only matter to a later render pass of the same frame.
                    descriptor.depthAttachment.storeAction = defer_stores ? MTLStoreActionUnknown
                        : resolves ? MTLStoreActionStoreAndMultisampleResolve : MTLStoreActionStore;
                    open.depth_store_open = defer_stores;
                    open.depth_resolves   = resolves;
                    if (! defer_stores) ++impl.frame_encodes.stored_depth_attachments;
                }
                open.encoder = [command renderCommandEncoderWithDescriptor:descriptor];
                if (open.encoder == nil) {
                    open.depth_store_open = open.multisample_store_open = false;
                    return abandon_frame("a render pass could not be started");
                }
                if (gpu_labels) {
                    // How the render pass opens, which is what its memory traffic depends on.
                    const auto load = desc.depth_only ? descriptor.depthAttachment.loadAction
                                                      : descriptor.colorAttachments[0].loadAction;
                    open.label = pass_label(i) +
                                 (opens_with_copy               ? " {opening copy}"
                                  : load == MTLLoadActionLoad  ? " {load}"
                                  : load == MTLLoadActionClear ? " {clear}"
                                                               : " {dontcare}");
                }
                open.target           = attachment;
                open.resolved         = target;
                open.depth            = depth;
                open.began_with_clear = clears;
                open.clear_color      = desc.clear_color;
                ++impl.frame_encodes.render_passes;
                if (target == impl.scene_output_target) ++impl.frame_encodes.scene_output_passes;
                // Culling: none for a pass
                // without depth, the material's for one with it, against the
                // counter-clockwise front faces. Each draw sets the mode it needs below.
                [open.encoder setCullMode:static_cast<MTLCullMode>(kSceneCullMode)];
                [open.encoder setFrontFacingWinding:kSceneFrontFaceCounterClockwise
                                                        ? MTLWindingCounterClockwise
                                                        : MTLWindingClockwise];
                if (opens_with_copy) {
                    [open.encoder setViewport:(MTLViewport) { 0.0, 0.0, (double)target.width,
                                                              (double)target.height, 0.0, 1.0 }];
                    [open.encoder setScissorRect:(MTLScissorRect) { 0, 0, target.width, target.height }];
                    const auto copy_pipeline =
                        impl.scene_copy_pipelines.at(static_cast<uint32_t>(target.pixelFormat));
                    [open.encoder setRenderPipelineState:copy_pipeline];
                    [open.encoder setVertexBuffer:impl.present_vertices offset:0 atIndex:0];
                    [open.encoder setFragmentTexture:opening atIndex:0];
                    [open.encoder drawPrimitives:MTLPrimitiveTypeTriangleStrip
                                     vertexStart:0
                                     vertexCount:4];
                    open.pipeline = copy_pipeline;
                    open.viewport = { 0, 0, static_cast<uint32_t>(target.width),
                                      static_cast<uint32_t>(target.height) };
                    ++impl.frame_encodes.opening_copies;
                }
            } else if (gpu_labels) {
                open.joined.push_back(i);
            }
            open.last_position = position;

            if (draws) {
                id<MTLRenderCommandEncoder> encoder = open.encoder;
                // The tile of the target the draw covers: the whole target, or one of the
                // shadow atlas.
                const std::array<uint32_t, 4> viewport {
                    static_cast<uint32_t>(std::lround(desc.viewport[0] * desc.target_width)),
                    static_cast<uint32_t>(std::lround(desc.viewport[1] * desc.target_height)),
                    static_cast<uint32_t>(std::lround(desc.viewport[2] * desc.target_width)),
                    static_cast<uint32_t>(std::lround(desc.viewport[3] * desc.target_height)),
                };
                if (open.viewport != viewport) {
                    [encoder setViewport:(MTLViewport) { (double)viewport[0], (double)viewport[1],
                                                         (double)viewport[2], (double)viewport[3],
                                                         0.0, 1.0 }];
                    [encoder setScissorRect:(MTLScissorRect) { viewport[0], viewport[1], viewport[2],
                                                               viewport[3] }];
                    open.viewport = viewport;
                }
                if (desc.flip_winding != open.flipped) {
                    const bool ccw = kSceneFrontFaceCounterClockwise != desc.flip_winding;
                    [encoder setFrontFacingWinding:ccw ? MTLWindingCounterClockwise
                                                       : MTLWindingClockwise];
                    open.flipped = desc.flip_winding;
                }
                // One of the material's two programs, chosen from the format the
                // decoder produced for this frame. Both were built with the graph.
                const bool planes_active =
                    i < impl.video_plane_active.size() && impl.video_plane_active[i] != 0;
                id<MTLRenderPipelineState> pipeline =
                    pass.fetch_active ? pass.fetch_pipeline : planes_active ? pass.video_planes.pipeline : pass.pipeline;
                if (pipeline != open.pipeline) {
                    [encoder setRenderPipelineState:pipeline];
                    open.pipeline = pipeline;
                }
                if (pass.depth_stencil != open.depth_stencil) {
                    [encoder setDepthStencilState:pass.depth_stencil != nil
                        ? pass.depth_stencil : impl.disabled_depth_stencil];
                    // Keep nil as the logical disabled marker: the first draw
                    // in an encoder still needs no redundant default-state bind.
                    open.depth_stencil = pass.depth_stencil;
                }
                if (desc.cull_mode != open.cull_mode) {
                    [encoder setCullMode:static_cast<MTLCullMode>(desc.cull_mode)];
                    open.cull_mode = desc.cull_mode;
                }
                if (const std::array<float, 2> bias { desc.depth_bias_slope, desc.depth_bias_clamp };
                    bias != open.depth_bias) {
                    [encoder setDepthBias:0.0f slopeScale:bias[0] clamp:bias[1]];
                    open.depth_bias = bias;
                }

                const std::size_t geometry_slot =
                    static_cast<std::size_t>(impl.frame_slot) % kFramesInFlight;
                if (pass.dynamic_mesh) {
                    for (std::size_t v = 0; v < pass.dynamic_vertex_rings.size(); ++v) {
                        id<MTLBuffer> vertices = pass.dynamic_vertex_rings[v].empty()
                            ? pass.vertex_buffers[v] : pass.dynamic_vertex_rings[v][geometry_slot];
                        [encoder setVertexBuffer:vertices
                                          offset:0
                                         atIndex:pass.vertex_buffer_slots[v]];
                    }
                } else {
                    for (std::size_t v = 0; v < pass.vertex_buffers.size(); ++v) {
                        [encoder setVertexBuffer:pass.vertex_buffers[v]
                                          offset:0
                                         atIndex:pass.vertex_buffer_slots[v]];
                    }
                }
                const auto& active_slots =
                    planes_active ? pass.video_planes.texture_slots : pass.texture_slots;
                const int uniform_vertex_slot = planes_active
                                                    ? pass.video_planes.vertex_uniform_slot
                                                    : pass.vertex_uniform_slot;
                const int uniform_fragment_slot = planes_active
                                                      ? pass.video_planes.fragment_uniform_slot
                                                      : pass.fragment_uniform_slot;
                const uint32_t uniform_size =
                    planes_active ? pass.video_planes.uniform_size : pass.uniform_size;
                id<MTLBuffer> uniform_buffer = uniforms;
                NSUInteger    uniform_offset = pass.uniform_offset;
                if (planes_active) {
                    uniform_buffer = pass.video_planes.uniform_ring.empty()
                                         ? nil
                                         : pass.video_planes.uniform_ring[geometry_slot];
                    uniform_offset = 0;
                }
                if (uniform_size > 0 && uniform_buffer != nil) {
                    if (uniform_vertex_slot >= 0) {
                        [encoder setVertexBuffer:uniform_buffer
                                          offset:uniform_offset
                                         atIndex:(NSUInteger)uniform_vertex_slot];
                    }
                    if (uniform_fragment_slot >= 0) {
                        [encoder setFragmentBuffer:uniform_buffer
                                            offset:uniform_offset
                                           atIndex:(NSUInteger)uniform_fragment_slot];
                    }
                }
                // nil is bound as well: a render pass shared with the previous
                // draw still holds that draw's images, and a slot this draw
                // leaves empty has to read as empty, exactly as it would in a
                // render pass of its own.
                const auto bind_texture = [&encoder, &impl](const Impl::TextureSlotBinding& slot,
                                                             id<MTLTexture>                 texture,
                                                             id<MTLSamplerState>            sampler) {
                    if (texture != nil && ! TextureMatchesDeclaration(texture, slot.image)) {
                        texture = impl.standInTexture(slot.image);
                    }
                    if (texture == nil) sampler = nil;
                    if (slot.vertex_texture >= 0) {
                        [encoder setVertexTexture:texture atIndex:(NSUInteger)slot.vertex_texture];
                    }
                    if (slot.fragment_texture >= 0) {
                        [encoder setFragmentTexture:texture
                                            atIndex:(NSUInteger)slot.fragment_texture];
                    }
                    if (slot.vertex_sampler >= 0) {
                        [encoder setVertexSamplerState:sampler
                                               atIndex:(NSUInteger)slot.vertex_sampler];
                    }
                    if (slot.fragment_sampler >= 0) {
                        [encoder setFragmentSamplerState:sampler
                                                 atIndex:(NSUInteger)slot.fragment_sampler];
                    }
                };
                for (std::size_t t = 0; t < active_slots.size(); ++t) {
                    const auto& slot = active_slots[t];
                    if (! slot.bound()) continue;
                    if (pass.fetch_active && t == static_cast<std::size_t>(pass.reflection.framebuffer_slot))
                        continue;
                    // The video slot on the direct path binds the decoder's own
                    // two planes, through the same binding plan reflection
                    // produced, in place of the one image the other program
                    // samples.
                    if (planes_active && t == pass.video_planes.slot) {
                        const auto planes = impl.video.planes(desc.texture_keys[t]);
                        const bool valid  = planes.valid();
                        bind_texture(slot, valid ? planes.luma : nil, pass.samplers[t]);
                        bind_texture(pass.video_planes.chroma, valid ? planes.chroma : nil,
                                     pass.video_planes.chroma_sampler);
                        continue;
                    }
                    // A sprite sheet's current frame decides which uploaded
                    // image is bound; its rectangle inside that image arrives
                    // through the rotation and translation uniforms written
                    // above.
                    if (impl.coverShown(desc, t)) {
                        const auto& ring = impl.runtime_image_rings.at(desc.cover_keys[t]);
                        bind_texture(slot,
                                     ring.slots[static_cast<std::size_t>(impl.frame_slot) %
                                                kFramesInFlight],
                                     impl.samplerFor(ring.sample));
                        continue;
                    }
                    if ((desc.light_cookie_slots & (1u << t)) != 0) {
                        bind_texture(slot, impl.light_cookie_texture, impl.light_cookie_sampler);
                        continue;
                    }
                    int image_slot = -1;
                    if (const auto sprite = pass.sprites.find(t);
                        sprite != pass.sprites.end() && sprite->second.numFrames() > 0) {
                        image_slot = sprite->second.GetCurFrame().imageId;
                    }
                    bind_texture(slot,
                                 impl.resolveTexture(scene, desc.texture_keys[t], nullptr,
                                                     image_slot),
                                 pass.samplers[t]);
                }

                id<MTLBuffer> index_buffer = pass.index_buffer;
                if (pass.dynamic_mesh && !pass.dynamic_index_ring.empty()) {
                    index_buffer = pass.dynamic_index_ring[geometry_slot];
                }
                if (index_buffer != nil && pass.index_count > 0) {
                    if (! pass.draw_ranges.empty()) {
                        for (const auto& range : pass.draw_ranges) {
                            uint64_t offset_bytes = 0;
                            if (! CheckedMulU64(range.indexOffset, pass.index_element_size,
                                                offset_bytes) ||
                                offset_bytes > std::numeric_limits<NSUInteger>::max()) {
                                continue;
                            }
                            [encoder
                                drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                                           indexCount:range.indexCount
                                            indexType:pass.index_type
                                          indexBuffer:index_buffer
                                    indexBufferOffset:static_cast<NSUInteger>(offset_bytes)];
                        }
                    } else {
                        [encoder drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                                            indexCount:pass.index_count
                                             indexType:pass.index_type
                                           indexBuffer:index_buffer
                                     indexBufferOffset:0];
                    }
                } else if (pass.vertex_count > 0) {
                    [encoder drawPrimitives:MTLPrimitiveTypeTriangleStrip
                                vertexStart:0
                                vertexCount:pass.vertex_count];
                }
                open.drew = true;
            }
            if (desc.generate_mipmaps) {
                close_pass();
                generate_mipmaps(target, i);
            }
        }
        // A source whose last reader was the frame's last pass trades now.
        trade_copies_before(impl.descriptions.size());
        close_pass();
        impl.last_frame_encodes = impl.frame_encodes;

        // ---- presentation
        // What the composition reads besides the scene output's own pixels,
        // compared exactly with what the last presented composition read.
        const CGSize drawable_size = impl.layer.drawableSize;
        const auto   drawable_width  = static_cast<uint32_t>(std::max(1.0, drawable_size.width));
        const auto   drawable_height = static_cast<uint32_t>(std::max(1.0, drawable_size.height));
        const auto   composed_output =
            impl.targets.find(scene.ResolveRenderTargetName(SpecTex_Default));
        const auto layout = impl.scalingLayout(scene, drawable_width, drawable_height);
        impl.present_key.Clear();
        impl.present_key.AddPointer((__bridge const void*)impl.layer);
        impl.present_key.Add(drawable_width);
        impl.present_key.Add(drawable_height);
        impl.present_key.Add(static_cast<uint64_t>(impl.layer.pixelFormat));
        impl.present_key.AddPointer(composed_output != impl.targets.end()
                                        ? (__bridge const void*)composed_output->second
                                        : nullptr);
        impl.present_key.Add(static_cast<uint64_t>(static_cast<uint32_t>(layout.viewport_px.x)));
        impl.present_key.Add(static_cast<uint64_t>(static_cast<uint32_t>(layout.viewport_px.y)));
        impl.present_key.Add(static_cast<uint64_t>(static_cast<uint32_t>(layout.viewport_px.width)));
        impl.present_key.Add(static_cast<uint64_t>(static_cast<uint32_t>(layout.viewport_px.height)));
        impl.present_key.Add(static_cast<uint64_t>(static_cast<uint32_t>(layout.scissor_px.x)));
        impl.present_key.Add(static_cast<uint64_t>(static_cast<uint32_t>(layout.scissor_px.y)));
        impl.present_key.Add(static_cast<uint64_t>(static_cast<uint32_t>(layout.scissor_px.width)));
        impl.present_key.Add(static_cast<uint64_t>(static_cast<uint32_t>(layout.scissor_px.height)));
        impl.present_key.Add(impl.horizontal_flip ? 1u : 0u);
        // Where an SDR window sits in its cover raster, which places the picture.
        impl.present_key.Add((static_cast<uint64_t>(impl.raster_window.x) << 32) |
                             impl.raster_window.y);
        {
            // The bars' colour, in two words of the key.
            const auto bars = impl.BorderColorFor(scene);
            impl.present_key.Add((static_cast<uint64_t>(std::bit_cast<uint32_t>(bars[0])) << 32) |
                                 std::bit_cast<uint32_t>(bars[1]));
            impl.present_key.AddFloat(bars[2]);
        }
        // Turning upscaling on or off changes the picture of a scene that changed nothing.
        impl.present_key.Add(MetalUpscalingEnabled() ? 1u : 0u);
        // The copy's rectangle, which no other word of the key follows: it moves with the
        // display and the mode, never with the picture.
        impl.present_key.Add(layout.backdrop ? 1u : 0u);
        impl.present_key.Add(layout.backdrop ? static_cast<uint64_t>(static_cast<uint32_t>(layout.backdrop_px.x)) : 0u);
        impl.present_key.Add(layout.backdrop ? static_cast<uint64_t>(static_cast<uint32_t>(layout.backdrop_px.y)) : 0u);
        impl.present_key.Add(layout.backdrop ? static_cast<uint64_t>(static_cast<uint32_t>(layout.backdrop_px.width)) : 0u);
        impl.present_key.Add(layout.backdrop ? static_cast<uint64_t>(static_cast<uint32_t>(layout.backdrop_px.height)) : 0u);

        // Every pass reused or drawing nothing, no feedback trade and no video
        // frame imported: the scene output holds exactly the pixels the last
        // composition read. With identical composition inputs, composing and
        // presenting again would put the same picture back. An import is never
        // dropped with its buffer: it may have encoded a conversion the next
        // frame's passes would then sample unwritten.
        const bool video_still = impl.video_reuse ? ! impl.video_imported : impl.video.empty();
        const bool nothing_encoded = impl.frame_encodes.render_passes == 0 &&
                                     impl.frame_encodes.blit_passes == 0 &&
                                     impl.frame_swaps.empty() && impl.pooled_moves == 0 &&
                                     video_still && impl.pending_target_clears.empty();
        if (render::SceneOptimizationEnabled() && nothing_encoded &&
            impl.present_gate.Matches(impl.present_key, {})) {
            // The buffer holds nothing and is dropped uncommitted, so the slot
            // is released here and the uniform ring does not advance: the next
            // frame rewrites the slot this one filled, which no GPU work reads.
            // A pending poster is served by the poster request itself, which
            // composes the retained output without a frame.
            dispatch_semaphore_signal(impl.inflight);
            if (impl.counters != nullptr) impl.counters->Add(OWE_RC_PRESENTS_SKIPPED_UNCHANGED);
            return true;
        }

        id<CAMetalDrawable> drawable = [impl.layer nextDrawable];
        if (drawable == nil) {
            // The layer has no drawable to give right now. The passes already
            // encoded still run, so the targets and the reuse plan agree, but
            // nothing reaches the surface: `presented` stays false and the
            // next frame presents whatever it would have.
            impl.present_gate.Invalidate();
            dispatch_semaphore_t semaphore = impl.inflight;
            [command addCompletedHandler:^(id<MTLCommandBuffer>) {
              dispatch_semaphore_signal(semaphore);
            }];
            [command commit];
            impl.pending_target_clears.clear();
            impl.frame_slot  = (impl.frame_slot + 1) % kFramesInFlight;
            impl.frame_drawn = true;
            return true;
        }
#ifdef WESCENE_BUILD_TESTS
        const bool composition_refused = std::exchange(impl.refuse_next_composition, false);
#else
        constexpr bool composition_refused = false;
#endif
        if (composition_refused || ! impl.encodeComposition(command, drawable.texture, scene, true)) {
            // Nothing wrote the drawable. Presenting it would show what it held
            // frames ago, or nothing at all when it is new, and recording the
            // present would then keep that picture up as unchanged. The frame
            // fails like any other encode failure: nothing is committed, and the
            // host's failure and recovery path runs.
            return abandon_frame("the frame could not be composed onto the surface");
        }

        // The poster draws the same composition into a texture this process
        // owns. It costs nothing unless a request is pending, and it never
        // reads the drawable, holds one, or makes the layer readable. A capture
        // that fails is not a failed frame: the wallpaper is already drawn, and
        // the capture keeps its own diagnostic for the next service call.
        impl.poster.encodeIfRequested(
            command, (uint32_t)drawable.texture.width, (uint32_t)drawable.texture.height,
            scene.output_linear ? MTLPixelFormatBGRA8Unorm_sRGB : MTLPixelFormatBGRA8Unorm,
            [&impl, &scene](id<MTLCommandBuffer> poster_command, id<MTLTexture> destination) {
                return impl.encodeComposition(poster_command, destination, scene);
            });

        dispatch_semaphore_t semaphore = impl.inflight;
        [command addCompletedHandler:^(id<MTLCommandBuffer>) {
          dispatch_semaphore_signal(semaphore);
        }];
        // While counting, the drawable reports when it was shown, or that it
        // never was. Counting off, nothing is asked for: one relaxed load.
        if (RendererCounters::Enabled() && impl.counters != nullptr && PresentFeedbackEnabled()) {
            if (! impl.present_feedback_armed || impl.present_feedback_display != impl.display_id) {
                impl.present_feedback->Restart(
                    impl.counters,
                    std::chrono::duration<double>(DisplayRefreshPeriod(impl.display_id)).count());
                impl.present_feedback_armed   = true;
                impl.present_feedback_display = impl.display_id;
            }
            std::shared_ptr<PresentFeedback> feedback = impl.present_feedback;
            const uint64_t                   sequence = feedback->Sequence();
            [drawable addPresentedHandler:^(id<MTLDrawable> shown) {
              feedback->Record(shown.presentedTime, sequence);
            }];
        } else {
            impl.present_feedback_armed = false;
        }
        // Held, the frame shows no sooner than the hold after the one on screen
        // was shown: at the refresh the clock's cadence aims at rather than one
        // early when this frame happened to be ready just before a refresh.
        // Ready late, it still shows at the next refresh.
        const double hold = PresentPacingSwitch().load(std::memory_order_relaxed) ? impl.present_hold : 0.0;
        if (hold > 0.0) {
            [command presentDrawable:drawable afterMinimumDuration:hold];
        } else {
            [command presentDrawable:drawable];
        }
#ifdef WESCENE_BUILD_TESTS
        impl.last_present_hold = hold;
        if (hold > 0.0) ++impl.held_presents;
#endif
        [command commit];
        // Committed, so the clears of a resize have run ahead of everything else in it.
        impl.pending_target_clears.clear();

        impl.frame_slot = (impl.frame_slot + 1) % kFramesInFlight;
        impl.frame_drawn = true;
        // With scene optimisation off nothing is remembered, so turning it
        // back on starts from a real present.
        if (render::SceneOptimizationEnabled()) {
            impl.present_gate.Record(impl.present_key, {});
        } else {
            impl.present_gate.Invalidate();
        }
        // Published here, on the thread that owns the pass table, so the host
        // reads a value rather than a table another thread is rewriting.
        impl.reported_path.store(impl.framePathReport(planes_enabled));
        if (impl.counters != nullptr) impl.counters->Add(OWE_RC_PRESENT_REQUESTS);
        // `scene.first_frame_ok` belongs to the frame handler: setting it here
        // would satisfy its own check before it ran and swallow the one edge
        // it reports to the host.
        if (presented != nullptr) *presented = true;
        return true;
    }
}

PosterServiceResult MetalRender::ServicePosterRequest(Scene& scene)
{
    if (pImpl == nullptr || ! pImpl->inited || ! pImpl->graph_ready) {
        return PosterServiceResult::NoFrameYet;
    }
    // Composing the output image before the compiled graph has ever been drawn
    // would publish an empty picture as the wallpaper.
    if (! pImpl->frame_drawn) return PosterServiceResult::NoFrameYet;
    // The window drawn last does not hold the layout the poster would be composed with.
    if (pImpl->raster_window_stale) return PosterServiceResult::NoFrameYet;

    @autoreleasepool {
        auto& impl = *pImpl;

        uint32_t       width  = std::max<uint32_t>(1, impl.output_width);
        uint32_t       height = std::max<uint32_t>(1, impl.output_height);
        MTLPixelFormat format = impl.drawable_format;
        if (impl.layer != nil) {
            const CGSize size = impl.layer.drawableSize;
            if (size.width >= 1.0 && size.height >= 1.0) {
                width  = (uint32_t)size.width;
                height = (uint32_t)size.height;
            }
            if (impl.layer.pixelFormat != MTLPixelFormatInvalid) format = impl.layer.pixelFormat;
        }

        id<MTLCommandBuffer> command = [impl.queue commandBuffer];
        if (command == nil) {
            impl.last_error = "a Metal command buffer could not be created";
            return PosterServiceResult::Failed;
        }

        // Deliberately outside the in-flight semaphore and the uniform ring:
        // this re-composes the retained output image rather than re-running the
        // scene, so it needs no uniform slot, and taking a frame slot would let
        // an idle wallpaper -- one that never completes another frame to signal
        // it -- wait forever.
        const auto outcome = impl.poster.encodeIfRequested(
            command, width, height,
            scene.output_linear ? MTLPixelFormatBGRA8Unorm_sRGB : MTLPixelFormatBGRA8Unorm,
            [&impl, &scene](id<MTLCommandBuffer> poster_command, id<MTLTexture> destination) {
                return impl.encodeComposition(poster_command, destination, scene);
            });

        switch (outcome) {
        case MetalPosterCapture::Outcome::Encoded:
            [command commit];
            return PosterServiceResult::Submitted;
        case MetalPosterCapture::Outcome::Busy: return PosterServiceResult::Busy;
        case MetalPosterCapture::Outcome::Failed:
            impl.last_error = impl.poster.lastError();
            return PosterServiceResult::Failed;
        case MetalPosterCapture::Outcome::NotRequested:
            return PosterServiceResult::NotRequested;
        }
        return PosterServiceResult::Failed;
    }
}


#ifdef WESCENE_BUILD_TESTS
uint32_t MetalRender::SurfacePixelFormatForTests() const {
    return pImpl && pImpl->layer ? uint32_t(pImpl->layer.pixelFormat) : 0;
}
bool MetalRender::SurfaceEDREnabledForTests() const {
    return pImpl && pImpl->layer && pImpl->layer.wantsExtendedDynamicRangeContent;
}
bool MetalRender::ReadCompositionForTests(Scene& scene, uint32_t pixel_format,
    std::vector<uint8_t>& rgba, uint32_t& width, uint32_t& height, std::vector<float>* radiance) {
    if (!pImpl || !pImpl->frame_drawn) return false;
    @autoreleasepool {
        auto& impl = *pImpl;
        auto descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormat(pixel_format)
            width:std::max(1u,impl.output_width) height:std::max(1u,impl.output_height) mipmapped:NO];
        descriptor.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        id<MTLTexture> texture = [impl.device newTextureWithDescriptor:descriptor];
        id<MTLCommandBuffer> command = [impl.queue commandBuffer];
        if (!texture || !command || !impl.encodeComposition(command,texture,scene)) return false;
        [command commit];
        const std::string key("__test_composition_readback");
        if (impl.targets.contains(key)) return false;
        impl.targets.emplace(key,texture);
        const bool result = ReadRenderTargetForTests(key,rgba,width,height,radiance);
        impl.targets.erase(key);
        return result;
    }
}

bool MetalRender::ReadRenderTargetForTests(const std::string& key, std::vector<uint8_t>& rgba,
                                           uint32_t& width, uint32_t& height,
                                           std::vector<float>* radiance)
{
    @autoreleasepool {
        const auto found = pImpl->targets.find(key);
        if (found == pImpl->targets.end()) return false;
        id<MTLTexture> texture = found->second;
        width  = static_cast<uint32_t>(texture.width);
        height = static_cast<uint32_t>(texture.height);
        const bool half_float = texture.pixelFormat == MTLPixelFormatRGBA16Float;
        // A depth target reads back as one float per texel: `radiance` holds the depth in
        // every lane and `rgba` its 8-bit picture.
        const bool depth = texture.pixelFormat == MTLPixelFormatDepth32Float;
        const NSUInteger bytes_per_row = texture.width * (half_float ? 8 : 4);
        id<MTLBuffer>    staging       = [pImpl->device newBufferWithLength:bytes_per_row * texture.height
                                                            options:MTLResourceStorageModeShared];
        if (staging == nil) return false;

        id<MTLCommandBuffer>      command = [pImpl->queue commandBuffer];
        id<MTLBlitCommandEncoder> blit    = [command blitCommandEncoder];
        [blit copyFromTexture:texture
                  sourceSlice:0
                  sourceLevel:0
                 sourceOrigin:MTLOriginMake(0, 0, 0)
                   sourceSize:MTLSizeMake(texture.width, texture.height, 1)
                     toBuffer:staging
            destinationOffset:0
       destinationBytesPerRow:bytes_per_row
     destinationBytesPerImage:bytes_per_row * texture.height];
        [blit endEncoding];
        [command commit];
        // Deliberately synchronous, and deliberately not on the frame path:
        // a readback has no later point at which to observe completion.
        [command waitUntilCompleted];

        const size_t samples = static_cast<size_t>(width) * height * 4;
        rgba.resize(samples);
        if (radiance != nullptr) radiance->resize(samples);
        const auto* source = static_cast<const uint8_t*>(staging.contents);
        for (size_t i = 0; i < samples; ++i) {
            const float value = depth
                ? reinterpret_cast<const float*>(source)[i / 4]
                : half_float
                ? HalfFloatToFloat(reinterpret_cast<const uint16_t*>(source)[i])
                : static_cast<float>(source[i]) / 255.0f;
            if (radiance != nullptr) (*radiance)[i] = value;
            rgba[i] = half_float || depth
                ? static_cast<uint8_t>(std::lround(std::clamp(value, 0.0f, 1.0f) * 255.0f))
                : source[i];
        }
        return true;
    }
}

void* MetalRender::CommandQueueForTests() const
{
    return (__bridge void*)pImpl->queue;
}

uint64_t MetalRender::RuntimeImageUploadsForTests() const
{
    return pImpl == nullptr ? 0 : pImpl->runtime_image_uploads;
}

MetalRender::FrameEncodeCountsForTests MetalRender::LastFrameEncodeCountsForTests() const
{
    if (pImpl == nullptr) return {};
    const auto& last = pImpl->last_frame_encodes;
    return { last.render_passes,  last.scene_output_passes,      last.blit_passes,
             last.loaded_passes, last.opening_copies,            last.stored_depth_attachments,
             last.stored_multisample_attachments, last.loaded_bytes, last.copied_bytes,
             last.traded_copies, last.noop_draws, last.skipped_clears, last.skipped_copies };
}

void MetalRender::SetTargetSharingForTests(bool enabled) { TargetSharingSwitch().store(enabled); }

bool MetalRender::SetColorDescriptorReuseForTests(bool enabled)
{
    return ColorDescriptorReuseSwitch().exchange(enabled);
}

void MetalRender::SetOverwriteLoadElisionForTests(bool enabled)
{
    OverwriteLoadElisionSwitch().store(enabled);
}

void MetalRender::SetAttachmentStoreElisionForTests(bool enabled)
{
    AttachmentStoreElisionSwitch().store(enabled);
}

void MetalRender::SetGpuLabelsForTests(int mode)
{
    GpuLabelSwitch().store(mode == 0   ? GpuLabelMode::Off
                           : mode == 2 ? GpuLabelMode::Split
                                       : GpuLabelMode::On);
}

std::vector<std::string> MetalRender::GpuPassLabelsForTests() const
{
    return pImpl != nullptr ? pImpl->pass_labels : std::vector<std::string> {};
}
bool MetalRender::SetProgrammableBlendingForTests(bool enabled) { return ProgrammableBlendingSwitch().exchange(enabled); }

void MetalRender::SetCopyTradesForTests(bool enabled) { CopyTradesSwitch().store(enabled); }
bool MetalRender::SetSceneOpeningReuseForTests(bool enabled) { return SceneOpeningReuseSwitch().exchange(enabled); }
bool MetalRender::SetSkipEmptyDrawsForTests(bool enabled) { return EmptyDrawSkipSwitch().exchange(enabled); }
void MetalRender::SetSkipNoopDrawsForTests(bool enabled) { NoopDrawSkipSwitch().store(enabled); }
void MetalRender::SetHiddenLayerWorkForTests(bool enabled) { HiddenLayerWorkSwitch().store(enabled); }
void MetalRender::SetVideoReuseForTests(bool enabled) { VideoReuseSwitch().store(enabled); }
bool MetalRender::SetLayerLocalSignaturesForTests(bool enabled)
{
    return LayerLocalSignaturesSwitch().exchange(enabled);
}

void MetalRender::SetAudioReuseForTests(bool enabled) { AudioReuseSwitch().store(enabled); }
void MetalRender::SetParallaxReuseForTests(bool enabled) { ParallaxReuseSwitch().store(enabled); }

int MetalRender::SetSdrFramingOverrideForTests(int forced)
{
    return SdrDisplayFramingOverride().exchange(forced < 0 ? -1 : forced == 0 ? 0 : 1);
}

MetalRender::RasterWindowForTests MetalRender::RasterWindowStateForTests() const
{
    if (pImpl == nullptr) return {};
    const auto& window = pImpl->raster_window;
    return { window.cover.width, window.cover.height, window.x, window.y, window.size.width,
             window.size.height, window.Framed(), pImpl->raster_window_stale };
}

uint64_t MetalRender::RenderTargetBytesForTests() const
{
    return RenderTargetBytes();
}

MetalLoadAction MetalRender::FirstSceneOutputLoadForTests() const {
    for (std::size_t position = 0; position < pImpl->descriptions.size(); ++position) {
        const auto& desc = pImpl->descriptions[pImpl->passAt(position)];
        if (desc.enabled && desc.target_key == pImpl->scene_output_key &&
            desc.kind != MetalPassKind::Virtual) return desc.load_action;
    }
    return MetalLoadAction::DontCare;
}

uint64_t MetalRender::GeometryBufferBytesForTests() const {
    return GeometryBufferBytes();
}

uint64_t MetalRender::ModelDataUploadBytesForTests() const {
    return pImpl ? pImpl->model_data_upload_bytes : 0;
}

MetalRender::DynamicUploadBytesForTests MetalRender::DynamicGeometryUploadBytesForTests() const {
    if (! pImpl) return {};
    return { .vertex = pImpl->dynamic_vertex_upload_bytes, .index = pImpl->dynamic_index_upload_bytes };
}

bool MetalRender::SetDynamicUploadDeltaForTests(bool enabled) {
    return DynamicUploadDeltaSwitch().exchange(enabled);
}

std::vector<uint32_t> MetalRender::MultisampleCountsForTests() const
{
    std::vector<uint32_t> counts;
    for (const auto* table : { &pImpl->ms_targets, &pImpl->ms_depth_targets }) {
        for (const auto& [name, texture] : *table) {
            (void)name;
            if (texture != nil) counts.push_back(static_cast<uint32_t>(texture.sampleCount));
        }
    }
    return counts;
}

uint64_t MetalRender::ProgramCompilesForTests() { return MetalProgramCache::shared().compileCount(); }

uint64_t MetalRender::LightFeatureUpdatesForTests() const { return pImpl->light_feature_updates; }
void MetalRender::RefuseNextCompositionForTests() { pImpl->refuse_next_composition = true; }

std::chrono::nanoseconds MetalRender::LastPresentHoldForTests() const
{
    return std::chrono::round<std::chrono::nanoseconds>(
        std::chrono::duration<double>(pImpl->last_present_hold));
}

uint64_t MetalRender::HeldPresentsForTests() const { return pImpl->held_presents; }

bool MetalRender::SetPresentPacingForTests(bool enabled) { return PresentPacingSwitch().exchange(enabled); }

const void* MetalRender::ImportedImageForTests(const std::string& key, std::size_t slot) const
{
    const auto found = pImpl->images.find(key);
    if (found == pImpl->images.end() || slot >= found->second.size()) return nullptr;
    return (__bridge const void*)found->second[slot];
}

uint64_t MetalRender::SharedImageBytesForTests() { return SharedImageCache::shared().liveBytes(); }
std::size_t MetalRender::SharedImageEntriesForTests() { return SharedImageCache::shared().entries(); }
uint64_t MetalRender::ImageUploadsForTests() { return SharedImageCache::shared().uploads(); }
uint64_t MetalRender::ImagesOptimizedForTests() { return SharedImageCache::shared().optimized(); }
void MetalRender::SetImageOptimizationForTests(bool enabled)
{
    SharedImageCache::setOptimizationForTests(enabled);
}

bool MetalRender::PipelineArchiveServesEverySeenPipelineForTests()
{
    return MetalProgramCache::shared().archiveServesEverySeenPipeline();
}

void MetalRender::WaitForPipelineArchiveWritesForTests()
{
    MetalProgramCache::shared().finishArchiveWrites();
}

MetalRender::ArchiveResidency MetalRender::PipelineArchiveResidencyForTests()
{
    return MetalProgramCache::shared().archiveResidency();
}

MetalRender::ArchiveStoreState MetalRender::PipelineArchiveStoreForTests(std::string_view archive_root)
{
    return MetalProgramCache::shared().archiveStore(archive_root);
}

void MetalRender::SuspendPipelineArchiveQueueForTests(bool suspended)
{
    MetalProgramCache::shared().suspendArchiveQueue(suspended);
}

bool MetalRender::BuildArchivedPipelineForTests(std::string_view archive_root, uint32_t variant)
{
    return MetalProgramCache::shared().buildArchivedPipeline(archive_root, variant);
}
#endif

} // namespace wallpaper::metal
