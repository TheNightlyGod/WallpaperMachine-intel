#pragma once

#include <nlohmann/json_fwd.hpp>
#include <optional>
#include <string>
#include <string_view>

namespace wallpaper::fs
{
class VFS;
}

namespace wallpaper::layer_assets
{

bool IsComposeLayerModel(std::string_view path);
nlohmann::json WithExternalMaterials(const nlohmann::json& objects, fs::VFS& vfs);

struct ScriptLayerAsset {
    enum class Kind { Image, Particle, Model, Unsupported };
    Kind kind;
    std::optional<std::string> size_texture;
};

std::optional<ScriptLayerAsset> ReadScriptLayerAsset(fs::VFS& vfs, const std::string& path);

} // namespace wallpaper::layer_assets
