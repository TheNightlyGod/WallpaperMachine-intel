#include "Runtime/SceneRuntimeContext.hpp"
#include "Scene/SceneNode.h"
#include "Utils/Logging.h"

#include <algorithm>
#include <filesystem>

namespace wallpaper
{
namespace
{
// A script spells a path with either kind of separator; the registry keeps one spelling.
std::string NormalizeTemplatePath(std::string_view value) {
    if (value.empty()) return {};
    std::string text(value);
    std::replace(text.begin(), text.end(), '\\', '/');
    std::string normal = std::filesystem::path(text).lexically_normal().generic_string();
    // "." is what an empty-looking path normalises to.
    return normal == "." ? std::string {} : normal;
}

// `<folder>/workshop/<id>/<rest>` split into its parts, when it is that.
struct WorkshopPath {
    std::string folder;
    std::string id;
    std::string rest;
};
bool IsWorkshopId(std::string_view id) {
    return !id.empty() && std::all_of(id.begin(), id.end(), [](char c) { return c >= '0' && c <= '9'; });
}

std::optional<WorkshopPath> SplitWorkshopPath(std::string_view path) {
    const auto first = path.find('/');
    if (first == std::string_view::npos || first == 0) return std::nullopt;
    constexpr std::string_view kMarker = "workshop/";
    if (path.substr(first + 1, kMarker.size()) != kMarker) return std::nullopt;
    const auto id_begin = first + 1 + kMarker.size();
    const auto id_end   = path.find('/', id_begin);
    if (id_end == std::string_view::npos) return std::nullopt;
    if (id_end + 1 >= path.size()) return std::nullopt;
    const auto id = path.substr(id_begin, id_end - id_begin);
    if (!IsWorkshopId(id)) return std::nullopt;
    return WorkshopPath { std::string(path.substr(0, first)), std::string(id),
                          std::string(path.substr(id_end + 1)) };
}

// Where the editor puts an asset imported from the Workshop: `models/bar.json`
// of item 123 lands at `models/workshop/123/bar.json`. Empty for anything that
// is not a numeric item id or already names a workshop folder.
std::string MakeWorkshopAssetPath(std::string_view asset_path, std::string_view workshop_id) {
    if (!IsWorkshopId(workshop_id)) return {};

    const std::string normalized = NormalizeTemplatePath(asset_path);
    const std::size_t slash      = normalized.find('/');
    if (slash == std::string::npos) return {};
    if (slash == 0 || slash + 1 >= normalized.size()) return {};

    const std::string folder = normalized.substr(0, slash + 1);
    const std::string rest   = normalized.substr(slash + 1);
    if (rest.starts_with("workshop/")) return {};
    return folder + "workshop/" + std::string(workshop_id) + "/" + rest;
}
} // namespace

void SceneRuntimeContext::LayerPlacement::Apply(SceneRuntimeContext& runtime, const std::string& key) const {
    if (!parent.empty()) runtime.SetNodeParent(key, parent);
    if (origin) runtime.SetNodeTranslate(key, *origin);
    if (scale) runtime.SetNodeScale(key, *scale);
    if (angles) runtime.SetNodeRotation(key, *angles);
}

void SceneRuntimeContext::RegisterLayerTemplate(std::string                template_path,
                                                std::shared_ptr<SceneNode> node,
                                                linalg::Vector2f            size) {
    if (node == nullptr) return;
    StoreLayerTemplate(NormalizeTemplatePath(template_path), { std::move(node), size, {} });
}

void SceneRuntimeContext::RegisterLayerAssetFactory(std::string template_path, LayerAssetFactory factory) {
    if (factory) StoreLayerTemplate(NormalizeTemplatePath(template_path),
                                    { nullptr, linalg::Vector2f::Zero(), std::move(factory) });
}

void SceneRuntimeContext::StoreLayerTemplate(std::string path, LayerTemplate value) {
    if (path.empty()) return;
    // The layer that goes by this node's name came from this path, which is how a script in a
    // layer of a workshop item finds the rest of the item.
    if (value.node && ! value.node->Name().empty()) m_node_template_paths[value.node->Name()] = path;
    // `<folder>/workshop/<id>/<rest>` is also reachable as `<folder>/<rest>`.
    if (const auto workshop = SplitWorkshopPath(path); workshop.has_value()) {
        m_layer_templates.try_emplace(workshop->folder + "/" + workshop->rest, value);
    }
    m_layer_templates.insert_or_assign(std::move(path), std::move(value));
}

void SceneRuntimeContext::SetLayerTemplateLoader(std::function<bool(std::string_view)> loader) {
    m_layer_template_loader = std::move(loader);
    m_failed_layer_templates.clear();
    m_unsupported_layer_templates.clear();
}

void SceneRuntimeContext::ReportUnsupportedLayerTemplate(std::string_view template_path) {
    m_unsupported_layer_templates.emplace(template_path);
}

bool SceneRuntimeContext::LayerTemplate::NeedsReload() const {
    if (!node) return false;
    return !node->Camera().empty() || !node->GetChildren().empty();
}

const SceneRuntimeContext::TemplateEntry* SceneRuntimeContext::FindLayerTemplate(const std::string& path) const {
    const auto found = m_layer_templates.find(path);
    return found == m_layer_templates.end() ? nullptr : &*found;
}

const SceneRuntimeContext::TemplateEntry* SceneRuntimeContext::FindWorkshopSiblingTemplate(
    const std::string& path, std::string_view caller) const {
    const auto source = m_node_template_paths.find(std::string(caller));
    if (source == m_node_template_paths.end()) return nullptr;
    const auto workshop = SplitWorkshopPath(source->second);
    if (!workshop) return nullptr;
    const auto slash = path.find('/');
    if (slash == std::string::npos) return nullptr;
    const auto rest = path.substr(slash + 1);
    if (rest.starts_with("workshop/")) return nullptr;
    return FindLayerTemplate(path.substr(0, slash + 1) + "workshop/" + workshop->id + "/" + rest);
}

bool SceneRuntimeContext::TryLoadLayerTemplate(const std::string& path, std::string_view caller) {
    if (!m_layer_template_loader || m_failed_layer_templates.contains(path)) return false;
    if (!m_loading_layer_templates.insert(path).second) return false;
    const bool loaded = m_layer_template_loader(path);
    m_loading_layer_templates.erase(path);
    if (loaded) return true;
    if (m_failed_layer_templates.insert(path).second && m_unsupported_layer_templates.contains(path)) {
        LOG_INFO("createLayer unsupported template shape: current=\"%s\" template=\"%s\"",
                 std::string(caller).c_str(), path.c_str());
    }
    return false;
}

const SceneRuntimeContext::TemplateEntry* SceneRuntimeContext::FindOrLoadLayerTemplate(
    const std::string& path, std::string_view caller) {
    if (path.empty()) return nullptr;
    const auto* cached = FindLayerTemplate(path);
    if (cached || !TryLoadLayerTemplate(path, caller)) return cached;
    return FindLayerTemplate(path);
}

const SceneRuntimeContext::TemplateEntry* SceneRuntimeContext::ResolveLayerTemplate(
    std::string_view requested, std::string_view caller, std::string_view workshop_id) {
    const auto path = NormalizeTemplatePath(requested);
    if (path.empty()) return nullptr;
    const auto* entry = FindWorkshopSiblingTemplate(path, caller);
    if (!entry) entry = FindOrLoadLayerTemplate(path, caller);
    if (!entry) entry = FindOrLoadLayerTemplate(MakeWorkshopAssetPath(path, workshop_id), caller);
    if (!entry || !entry->second.NeedsReload()) return entry;

    if (!TryLoadLayerTemplate(entry->first, caller)) return nullptr;
    if (!entry->second.NeedsReload()) return entry;
    m_failed_layer_templates.insert(entry->first);
    return nullptr;
}

} // namespace wallpaper
