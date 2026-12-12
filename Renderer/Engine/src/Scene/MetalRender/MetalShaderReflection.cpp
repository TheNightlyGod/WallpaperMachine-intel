#include "MetalRender/MetalShaderReflection.hpp"

#include <nlohmann/json.hpp>

#include <bit>

namespace wallpaper::metal
{
namespace
{

bool ToDescriptorKind(std::string_view name, MetalDescriptorKind& out)
{
    if (name == "uniform_buffer") {
        out = MetalDescriptorKind::UniformBuffer;
        return true;
    }
    if (name == "sampled_image") {
        out = MetalDescriptorKind::SampledImage;
        return true;
    }
    if (name == "combined_image_sampler") {
        out = MetalDescriptorKind::CombinedImageSampler;
        return true;
    }
    if (name == "sampler") {
        out = MetalDescriptorKind::Sampler;
        return true;
    }
    return false;
}

} // namespace

const MetalUniformMember* MetalShaderReflection::member(std::string_view name) const
{
    const auto* block = uniformBlock();
    if (block == nullptr) return nullptr;
    const auto found = block->members.find(std::string(name));
    if (found == block->members.end()) return nullptr;
    return &found->second;
}

namespace {

bool IsValidFetchAxis(const nlohmann::json& value)
{
    if (! value.is_number_unsigned()) return false;
    const auto extent = value.get<nlohmann::json::number_unsigned_t>();
    return extent <= 16384 && std::has_single_bit(extent);
}

bool IsValidFetchExtent(const nlohmann::json& fetch, nlohmann::json::const_iterator extent)
{
    if (extent == fetch.end()) return true;
    if (! extent->is_array() || extent->size() != 2) return false;
    return IsValidFetchAxis((*extent)[0]) && IsValidFetchAxis((*extent)[1]);
}

bool IsValidFetchProjection(const nlohmann::json& fetch,
                            nlohmann::json::const_iterator projected,
                            nlohmann::json::const_iterator extent)
{
    if (projected == fetch.end()) return true;
    if (! projected->is_boolean() || ! projected->get<bool>()) return false;
    return extent == fetch.end();
}

bool IsValidFetchSlot(const nlohmann::json& fetch, nlohmann::json::const_iterator slot)
{
    if (slot == fetch.end() || ! slot->is_number_unsigned()) return false;
    return *slot < 32;
}

bool IsValidFetchMsl(const nlohmann::json& fetch, nlohmann::json::const_iterator msl)
{
    return msl != fetch.end() && msl->is_string();
}

void ParseFramebufferFetch(const nlohmann::json& document, MetalShaderReflection& out)
{
    const auto fetch = document.find("framebuffer_fetch");
    if (fetch == document.end() || ! fetch->is_object()) return;
    const auto slot      = fetch->find("slot");
    const auto msl       = fetch->find("msl");
    const auto extent    = fetch->find("extent");
    const auto projected = fetch->find("projected");
    if (! IsValidFetchSlot(*fetch, slot) || ! IsValidFetchMsl(*fetch, msl)) return;
    if (! IsValidFetchExtent(*fetch, extent) || ! IsValidFetchProjection(*fetch, projected, extent)) return;
    out.framebuffer_slot      = slot->get<int>();
    out.framebuffer_projected = projected != fetch->end();
    out.framebuffer_fragment  = msl->get<std::string>();
    if (extent != fetch->end()) out.framebuffer_extent = extent->get<std::array<uint32_t, 2>>();
}

void ParseReadUniforms(const nlohmann::json& document, MetalShaderReflection& out)
{
    const auto read = document.find("read_uniforms");
    if (read == document.end() || ! read->is_array()) return;
    std::unordered_set<std::string> names;
    for (const auto& name : *read) {
        if (! name.is_string()) return;
        names.insert(name.get<std::string>());
    }
    out.read_uniforms = std::move(names);
}

MetalDescriptorBinding::Image ParseDescriptorImage(std::string_view dimension)
{
    using Image = MetalDescriptorBinding::Image;
    if (dimension == "3d") return Image::D3;
    if (dimension == "2d_ms") return Image::D2Ms;
    if (dimension == "depth_2d") return Image::Depth2D;
    if (dimension == "2d") return Image::D2;
    return Image::Other;
}

bool SetReflectionError(std::string* error, std::string message)
{
    if (error != nullptr) *error = std::move(message);
    return false;
}

bool ParseDescriptorBinding(const nlohmann::json& descriptor, MetalShaderReflection& out, std::string* error)
{
    if (descriptor.value("set", 0u) != 0u) {
        return SetReflectionError(error, "the shader binds a resource outside descriptor set 0");
    }
    if (descriptor.value("count", 1u) != 1u) {
        return SetReflectionError(error, "the shader binds a descriptor array");
    }
    MetalDescriptorKind kind {};
    const auto          descriptor_name = descriptor.at("descriptor").get<std::string>();
    if (! ToDescriptorKind(descriptor_name, kind)) {
        return SetReflectionError(error, "the shader binds an unsupported resource kind: " + descriptor_name);
    }
    const auto dimension = descriptor.value("dimension", std::string("2d"));
    out.descriptors.push_back(MetalDescriptorBinding {
        .name       = descriptor.at("name").get<std::string>(),
        .binding    = descriptor.at("binding").get<uint32_t>(),
        .kind       = kind,
        .image      = ParseDescriptorImage(dimension),
        .comparison = descriptor.value("comparison", false),
    });
    return true;
}

bool ParseDescriptorBindings(const nlohmann::json& document, MetalShaderReflection& out, std::string* error)
{
    for (const auto& descriptor : document.value("descriptor_bindings", nlohmann::json::array())) {
        if (! ParseDescriptorBinding(descriptor, out, error)) return false;
    }
    return true;
}

MetalUniformBlock ParseUniformBlock(const nlohmann::json& block_json)
{
    MetalUniformBlock block {
        .name    = block_json.at("name").get<std::string>(),
        .size    = block_json.at("size").get<uint32_t>(),
        .binding = block_json.value("binding", 0u),
        .members = {},
    };
    for (const auto& member : block_json.value("members", nlohmann::json::array())) {
        block.members[member.at("name").get<std::string>()] = MetalUniformMember {
            .offset        = member.at("offset").get<uint32_t>(),
            .size          = member.at("size").get<uint32_t>(),
            .element_count = member.value("element_count", 1u),
            .array_count   = member.value("array_count", 0u),
            .array_stride  = member.value("array_stride", 0u),
        };
    }
    return block;
}

void ParseUniformBlocks(const nlohmann::json& document, MetalShaderReflection& out)
{
    for (const auto& block_json : document.value("uniform_blocks", nlohmann::json::array())) {
        out.blocks.push_back(ParseUniformBlock(block_json));
    }
}

void ParseVertexInputs(const nlohmann::json& document, MetalShaderReflection& out)
{
    for (const auto& input : document.value("vertex_inputs", nlohmann::json::array())) {
        out.inputs.push_back(MetalVertexInput {
            .name     = input.at("name").get<std::string>(),
            .location = input.at("location").get<uint32_t>(),
            .format   = input.at("format").get<std::string>(),
        });
    }
}

void ParseActiveTextureSlots(const nlohmann::json& document, MetalShaderReflection& out)
{
    for (const auto& slot : document.value("active_texture_slots", nlohmann::json::array())) {
        out.active_texture_slots.push_back(slot.get<uint32_t>());
    }
}

void ParseVertexPosition(const nlohmann::json& document, MetalShaderReflection& out)
{
    // The coverage facts: absent or malformed means not proven, never an error.
    const auto position = document.find("vertex_position");
    if (position == document.end() || ! position->is_object()) return;
    const auto input  = position->find("input");
    const auto matrix = position->find("matrix");
    if (input == position->end() || ! input->is_string()) return;
    if (matrix != position->end() && ! matrix->is_string()) return;
    out.vertex_position = MetalVertexPosition {
        .input  = input->get<std::string>(),
        .matrix = matrix == position->end() ? std::string {} : matrix->get<std::string>(),
    };
}

void ParseFragmentWrites(const nlohmann::json& document, MetalShaderReflection& out)
{
    const auto writes = document.find("fragment_always_writes");
    if (writes != document.end() && writes->is_boolean()) out.fragment_always_writes = writes->get<bool>();
}

std::optional<MetalColourFactor> ParseUniformColourFactor(const nlohmann::json& factor)
{
    const auto uniform   = factor.find("uniform");
    const auto component = factor.find("component");
    if (uniform == factor.end() || ! uniform->is_string()) return std::nullopt;
    if (component == factor.end() || ! component->is_number_unsigned()) return std::nullopt;
    if (component->get<uint64_t>() >= 4) return std::nullopt;
    return MetalColourFactor { .member = uniform->get<std::string>(), .component = component->get<uint32_t>() };
}

std::optional<MetalColourFactor> ParseConstantColourFactor(const nlohmann::json& factor)
{
    const auto bits = factor.find("constant_bits");
    if (bits == factor.end() || ! bits->is_number_unsigned()) return std::nullopt;
    if (bits->get<uint64_t>() > 0xffffffffull) return std::nullopt;
    return MetalColourFactor { .constant = std::bit_cast<float>(bits->get<uint32_t>()) };
}

std::optional<MetalColourFactor> ParseColourFactor(const nlohmann::json& factor)
{
    if (! factor.is_object()) return std::nullopt;
    if (auto uniform = ParseUniformColourFactor(factor)) return uniform;
    return ParseConstantColourFactor(factor);
}

void ParseFragmentColourChannel(const nlohmann::json& factors,
                                std::optional<std::vector<MetalColourFactor>>& slot)
{
    if (! factors.is_array() || factors.empty()) return;
    std::vector<MetalColourFactor> parsed;
    for (const auto& factor : factors) {
        auto item = ParseColourFactor(factor);
        if (! item) return;
        parsed.push_back(std::move(*item));
    }
    slot = std::move(parsed);
}

void ParseFragmentColour(const nlohmann::json& document, MetalShaderReflection& out)
{
    // Likewise for the fragment colour: a channel whose factors are not all readable is
    // left unproven, never guessed.
    const auto colour = document.find("fragment_colour");
    if (colour == document.end() || ! colour->is_array()) return;
    if (colour->size() != 4) return;
    for (std::size_t channel = 0; channel < 4; ++channel) {
        ParseFragmentColourChannel((*colour)[channel], out.fragment_colour[channel]);
    }
}

} // namespace

bool ParseMetalShaderReflection(std::string_view json, MetalShaderReflection& out,
                                std::string* error)
{
    out = MetalShaderReflection {};
    if (json.empty()) return SetReflectionError(error, "the shader reported no reflection data");

    nlohmann::json document;
    try {
        document = nlohmann::json::parse(json);
    } catch (const std::exception& e) {
        return SetReflectionError(error, std::string("unreadable shader reflection: ") + e.what());
    }

    try {
        if (! ParseDescriptorBindings(document, out, error)) return false;
        ParseUniformBlocks(document, out);
        ParseVertexInputs(document, out);
        ParseActiveTextureSlots(document, out);
        ParseVertexPosition(document, out);
        ParseFragmentWrites(document, out);
        ParseFramebufferFetch(document, out);
        // The same for the read members: a list of anything but names says nothing.
        ParseReadUniforms(document, out);
        ParseFragmentColour(document, out);
    } catch (const std::exception& e) {
        return SetReflectionError(error, std::string("unexpected shader reflection contents: ") + e.what());
    }

    return true;
}

} // namespace wallpaper::metal
