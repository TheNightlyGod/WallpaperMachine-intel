#include "WPSceneLayerAssets.hpp"

#include "Fs/VFS.h"
#include "wpscene/WPObjectSchema.hpp"

#include <utility>

namespace wallpaper::layer_assets
{
namespace
{

std::optional<nlohmann::json> ParseAssetObject(const std::string& text) {
    nlohmann::json object;
    if (!wpscene::ParseBoundedJson(text, object) || !object.is_object()) return std::nullopt;
    return object;
}

/// A file that is missing (the virtual file system has already said so) or empty
/// is no document, and is not parsed to log a second error.
std::optional<nlohmann::json> ReadTemplateObject(fs::VFS& vfs, const std::string& path) {
    const auto text = fs::GetFileContent(vfs, "/assets/" + path);
    return text.empty() ? std::nullopt : ParseAssetObject(text);
}

const nlohmann::json& Member(const nlohmann::json& object, const char* key) {
    const auto found = object.find(key);
    return found == object.end() ? wpscene::NoSettingValue() : *found;
}

std::optional<nlohmann::json> ScanReference(fs::VFS& vfs, const nlohmann::json& object, const char* key) {
    const auto* path = Member(object, key).get_ptr<const std::string*>();
    if (!path || path->empty()) return std::nullopt;
    const auto full_path = "/assets/" + *path;
    if (!vfs.Contains(full_path)) return std::nullopt;
    return ParseAssetObject(fs::GetFileContent(vfs, full_path));
}

const nlohmann::json& FirstArrayMember(const nlohmann::json& object, const char* key) {
    const auto& list = Member(object, key);
    return list.is_array() && !list.empty() ? list.front() : wpscene::NoSettingValue();
}

/// A model that gives no width takes the picture size of its material's first texture.
std::optional<std::string> TemplateSizeTexture(fs::VFS& vfs, const nlohmann::json& model) {
    if (model.contains("width")) return std::nullopt;
    const auto* path = Member(model, "material").get_ptr<const std::string*>();
    if (!path) return std::nullopt;
    const auto material = ReadTemplateObject(vfs, *path);
    if (!material) return std::nullopt;
    const auto& pass = FirstArrayMember(*material, "passes");
    const auto& texture = FirstArrayMember(pass, "textures");
    if (!texture.is_string()) return std::nullopt;
    return texture.get<std::string>();
}

bool CanCopyImageModel(const std::string& path, const nlohmann::json& model) {
    if (IsComposeLayerModel(path)) return false;
    return Member(model, "passthrough") != true && Member(model, "fullscreen") != true;
}

} // namespace

/// Wallpaper Engine composes a layer from the flags and shader of its model, not
/// from the model's path. These are the editor's two models of that kind: the
/// composition layer, and the one that also tests depth.
bool IsComposeLayerModel(std::string_view path) {
    return path == "models/util/composelayer.json" ||
           path == "models/util/composelayer_depthtest.json";
}

/// The object list with the files of each image object read into it: under
/// `__external`, the model the object names and the material that model names. The
/// layers those files sample are sources like the ones the object names itself (P2 R60),
/// and the scans of the object list look at the whole of each object.
nlohmann::json WithExternalMaterials(const nlohmann::json& objects, fs::VFS& vfs) {
    nlohmann::json scanned = objects;
    if (!scanned.is_array()) return scanned;
    for (auto& object : scanned) {
        auto model = ScanReference(vfs, object, "image");
        if (!model) continue;
        auto external = nlohmann::json::array();
        if (auto material = ScanReference(vfs, *model, "material")) {
            external.push_back(std::move(*material));
        }
        external.push_back(std::move(*model));
        object["__external"] = std::move(external);
    }
    return scanned;
}

std::optional<ScriptLayerAsset> ReadScriptLayerAsset(fs::VFS& vfs, const std::string& path) {
    using Kind = ScriptLayerAsset::Kind;
    if (path.empty()) return std::nullopt;
    if (path.ends_with(".mdl")) {
        if (!vfs.Contains("/assets/" + path)) return std::nullopt;
        return ScriptLayerAsset { Kind::Model, {} };
    }
    const auto model = ReadTemplateObject(vfs, path);
    if (!model) return std::nullopt;
    if (model->contains("emitter")) return ScriptLayerAsset { Kind::Particle, {} };
    if (!CanCopyImageModel(path, *model)) return ScriptLayerAsset { Kind::Unsupported, {} };
    return ScriptLayerAsset { Kind::Image, TemplateSizeTexture(vfs, *model) };
}

} // namespace wallpaper::layer_assets
