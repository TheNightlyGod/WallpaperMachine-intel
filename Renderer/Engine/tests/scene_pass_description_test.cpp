/// What BuildScenePassDescriptions makes of in-memory scenes, with pass merging off and on: the
/// steps MetalRender executes, in execution order, a line each and a second one for a draw's
/// own settings. No Metal device is needed.
#include "graph_contract_support.hpp"

#include "MetalRender/ScenePassDescription.hpp"
#include "Scene/SceneShadows.hpp"

#include <gtest/gtest.h>

#include <array>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <functional>
#include <initializer_list>
#include <memory>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

namespace graph_contract
{
namespace
{

using metal::MetalCullMode;
using metal::MetalPassKind;
using metal::ScenePassDescription;

constexpr const char* kKinds[]  = { "unsupported", "draw", "copy", "clear", "virtual" };
constexpr const char* kLoads[]  = { "dontcare", "load", "clear" };
constexpr const char* kAlphas[] = { "material", "source-over", "max" };
constexpr const char* kCulls[]  = { "none", "front", "back" };
constexpr const char* kBlends[] = { "off",    "translucent",       "additive",
                                    "normal", "alpha-to-coverage", "multiply" };
/// By Metal's compare function; only the ones a description can hold are named.
constexpr const char* kCompares[] = { "never",   "", "", "less-equal",
                                      "greater", "", "greater-equal" };

/// The background every case's scene clears to (see Prepare).
constexpr std::array<float, 4> kBackground { 0.25f, 0.5f, 0.75f, 1.0f };

template<std::size_t Count, typename Enum>
const char* Named(const char* const (&names)[Count], Enum value)
{
    return names[static_cast<std::size_t>(value)];
}

std::string Number(float value)
{
    char text[32];
    std::snprintf(text, sizeof text, "%g", static_cast<double>(value));
    return text;
}

std::string Numbers(const std::array<float, 4>& values)
{
    std::string out;
    for (std::size_t i = 0; i < values.size(); ++i) out += (i == 0 ? "" : ",") + Number(values[i]);
    return out;
}

std::string List(const std::vector<std::string>& items)
{
    std::string out;
    for (std::size_t i = 0; i < items.size(); ++i) out += (i == 0 ? "" : ",") + items[i];
    return "[" + out + "]";
}

/// The slots that are set, by position.
std::string Slots(const std::vector<bool>& slots)
{
    std::vector<std::string> set;
    for (std::size_t i = 0; i < slots.size(); ++i) {
        if (slots[i]) set.push_back(std::to_string(i));
    }
    return List(set);
}

std::string NameOf(const SceneNode* node)
{
    return node == nullptr ? std::string("none") : node->Name();
}

std::string Image(const std::string& key, uint32_t width, uint32_t height)
{
    return key + ' ' + std::to_string(width) + 'x' + std::to_string(height);
}

/// Appends each text whose condition holds.
void Append(std::string& out, std::initializer_list<std::pair<bool, std::string>> texts)
{
    for (const auto& [holds, text] : texts) {
        if (holds) out += text;
    }
}

/// A draw's settings beyond the defaults: what it draws and how, then what it binds.
std::string DrawDetails(const ScenePassDescription& draw)
{
    std::string out = "node=" + NameOf(draw.node) + " blend=" + Named(kBlends, draw.blend);
    Append(out, {
        { draw.alpha_rule != AlphaBlendRule::Material,
          std::string(" alpha=") + Named(kAlphas, draw.alpha_rule) },
        { draw.cull_mode != MetalCullMode::None,
          std::string(" cull=") + Named(kCulls, draw.cull_mode) },
        { draw.depth_test, std::string(" depth-test=") + Named(kCompares, draw.depth_compare) },
        { draw.depth_write, " depth-write" },
        { draw.depth_only, " depth-only clear-depth=" + Number(draw.clear_depth) },
        { ! draw.write_alpha, " no-alpha" },
        { draw.force_single_sample, " single-sample" },
        { draw.flip_winding, " flipped" },
        { draw.visibility_node != draw.node, " seen-as=" + NameOf(draw.visibility_node) },
        { ! draw.camera_override.empty(), " camera=" + draw.camera_override },
        { draw.material_slot != 0, " slot=" + std::to_string(draw.material_slot) },
        { draw.submesh_index != 0, " submesh=" + std::to_string(draw.submesh_index) },
        { draw.viewport != std::array<float, 4> { 0.0f, 0.0f, 1.0f, 1.0f },
          " viewport=" + Numbers(draw.viewport) },
        { draw.depth_bias_slope != 0.0f || draw.depth_bias_clamp != 0.0f,
          " bias=" + Number(draw.depth_bias_slope) + "," + Number(draw.depth_bias_clamp) },
        { ! draw.texture_keys.empty(), " textures=" + List(draw.texture_keys) },
        { ! draw.cover_keys.empty(), " covers=" + List(draw.cover_keys) },
        { ! draw.border_slots.empty(), " border-slots=" + Slots(draw.border_slots) },
        { draw.light_cookie_slots != 0,
          " cookie-slots=" + std::to_string(draw.light_cookie_slots) },
    });
    return out;
}

/// One step as MetalRender reads it: what it is, the image it writes and how that image
/// starts, then whatever the step sets beyond the defaults. The clear colour is named only
/// when it is not the one the step implies: the background for scene-colour, else none.
std::string Line(const ScenePassDescription& pass)
{
    std::string out = std::string(Named(kKinds, pass.kind)) + " '" + pass.name + "'";
    if (pass.kind == MetalPassKind::Copy) {
        out += " from " + Image(pass.source_key, pass.source_width, pass.source_height);
    }
    out += " -> " + Image(pass.target_key, pass.target_width, pass.target_height) + " " +
           Named(kLoads, pass.load_action);
    const auto implied = pass.uses_scene_clear_color ? kBackground : std::array<float, 4> {};
    Append(out, {
        { pass.uses_scene_clear_color, " scene-colour" },
        { pass.clear_color != implied, " colour=" + Numbers(pass.clear_color) },
        { pass.samples != 1, " samples=" + std::to_string(pass.samples) },
        { pass.sort_owner != nullptr, " owner=" + NameOf(pass.sort_owner) },
        { pass.reflection_pass, " reflection" },
        { pass.conditional_scene_clear, " conditional" },
        { ! pass.enabled, " off" },
        { pass.draw_snapshot, " snapshot" },
        { pass.scene_depth_attachment, " scene-depth" },
        { pass.reads_scene_depth, " reads-scene-depth" },
        { pass.shares_depth_attachment, " shares-depth" },
        { pass.generate_mipmaps, " mipmaps" },
    });
    if (pass.kind == MetalPassKind::CustomShader) out += "\n  " + DrawDetails(pass);
    return out;
}

/// What BuildScenePassDescriptions makes of `graph`, step by step, or why it refuses it.
std::string Described(Scene& scene, const rg::RenderGraph& graph)
{
    std::vector<ScenePassDescription> passes;
    std::string                       error;
    if (! metal::BuildScenePassDescriptions(scene, graph, passes, &error)) {
        return "refused: " + error;
    }
    std::string out;
    for (const auto& pass : passes) out += Line(pass) + "\n";
    return out;
}

/// The scene the cases build on: an output image of 640x360 and a background colour.
void Prepare(Scene& scene)
{
    defaults(scene);
    scene.clearColor = { kBackground[0], kBackground[1], kBackground[2] };
}

/// `made` as the parser makes a node: its mesh draws one submesh, with material slot 0.
std::shared_ptr<SceneNode> Drawn(std::shared_ptr<SceneNode> made)
{
    submesh(*made->Mesh(), 0);
    return made;
}

/// Sets whether passes merge, and puts the switch back however the test ends.
class MergeSwitch {
public:
    explicit MergeSwitch(bool enabled): m_was(SetScenePassMergeForTests(enabled)) {}
    ~MergeSwitch() { SetScenePassMergeForTests(m_was); }
    MergeSwitch(const MergeSwitch&)            = delete;
    MergeSwitch& operator=(const MergeSwitch&) = delete;

private:
    bool m_was;
};

/// Builds a scene with `build` over the defaults, through `sceneToRenderGraph`, once with pass
/// merging off and once with it on, and expects each time's descriptions.
void ExpectDescribed(void (*build)(Scene&), std::string_view unmerged, std::string_view merged)
{
    for (const bool merge : { false, true }) {
        SCOPED_TRACE(merge ? "pass merging on" : "pass merging off");
        const MergeSwitch use(merge);
        Scene             scene;
        Prepare(scene);
        build(scene);
        const auto graph = sceneToRenderGraph(scene);
        ASSERT_NE(graph, nullptr);
        EXPECT_EQ(Described(scene, *graph), merge ? merged : unmerged);
    }
}

/// As above, for a scene whose descriptions are the same with pass merging off and on.
void ExpectDescribed(void (*build)(Scene&), std::string_view either)
{
    ExpectDescribed(build, either, either);
}

// --- Scenes ------------------------------------------------------------------------

/// A hidden layer draws nothing, but the effect input its chain starts from is still cleared.
void AHiddenLayersEffectInput(Scene& scene)
{
    const auto hidden = Drawn(append(scene, "hidden_card", { "contract_picture" }));
    hidden->SetSkipRenderPass(true);
    effectLayer(scene, hidden);
}

std::shared_ptr<SceneNode> DepthTestedModel(Scene& scene, std::string name)
{
    auto  model       = Drawn(append(scene, std::move(name), { "contract_picture" }));
    auto& material    = *model->Mesh()->MaterialSlots()[0];
    material.blenmode    = BlendMode::Normal;
    material.depth_test  = true;
    material.depth_write = true;
    material.cull_mode   = CullMode::Back;
    return model;
}

/// Two depth-tested models into the scene's image, which has depth, and a flat card between
/// them binding an unbound slot, an alias, a cover and the light cookie, which stands for a
/// light's own cookie image the way the shadow setup aliases it.
void DepthTestedModelsAroundAFlatCard(Scene& scene)
{
    scene.renderTargets[std::string(SpecTex_Default)].withDepth = true;
    scene.shadows.cookie_features                             = true;
    scene.renderTargetAliases[kLightCookieAlias]              = "contract_cookie";
    DepthTestedModel(scene, "near_model");
    const auto card = Drawn(append(
        scene, "flat_card", { "contract_picture", "", "_alias_contract", kLightCookieAlias }));
    card->Mesh()->MaterialSlots()[0]->cover_slots = { "", "contract_cover" };
    DepthTestedModel(scene, "far_model");
}

/// A layer that samples the scene's image it draws into (the graph snapshots the image for
/// it), and post-processing that copies the image into a declared buffer and on into one only
/// the copy names.
void CopiesAndASnapshot(Scene& scene)
{
    const std::string auxiliary = "_rt_contract_auxiliary";
    target(scene, auxiliary, 320, 180);
    Drawn(append(scene, "scene_card", { "contract_picture" }));
    Drawn(append(scene, "screen_blend", { std::string(SpecTex_Default) }));
    const auto chain = post(scene);
    chain->steps.emplace_back(ScenePostProcessCopy { std::string(SpecTex_Default), auxiliary });
    chain->steps.emplace_back(ScenePostProcessCopy { auxiliary, "_rt_contract_named_by_copy" });
    chain->steps.emplace_back(ScenePostProcessPass {
        Drawn(node("after_copies", { "_rt_contract_named_by_copy" })),
        std::string(SpecTex_Default),
        0 });
}

/// Volumetric lighting reads the scene's depth (`_rt_volumetricsBack`), so every draw and clear
/// into the scene's image keeps it attached: the clear before an early reader too, and a flat
/// card between depth-tested models, which then shares no other attachment.
void VolumetricsReadingSceneDepth(Scene& scene)
{
    scene.renderTargets[std::string(SpecTex_Default)].withDepth = true;
    target(scene, "_rt_volumetricsBack", 640, 360);
    Drawn(append(scene, "screen_reader", { std::string(SpecTex_Default) }));
    DepthTestedModel(scene, "near_model");
    Drawn(append(scene, "card", { "contract_picture" }));
    DepthTestedModel(scene, "far_model");
    Drawn(append(scene, "fog", { "contract_picture", "_rt_volumetricsBack" }));
}

/// A mip-mapped buffer written, read, then written again with no reader after.
void AMipmappedBufferWrittenReadAndWrittenAgain(Scene& scene)
{
    const std::string mipmapped = "_rt_contract_mipmapped";
    target(scene, mipmapped);
    scene.renderTargets[mipmapped].has_mipmap   = true;
    scene.renderTargets[mipmapped].mipmap_level = 4;
    Drawn(append(scene, "first_writer", { "contract_picture" }, mipmapped));
    Drawn(append(scene, "reader", { mipmapped }));
    Drawn(append(scene, "second_writer", { "contract_picture" }, mipmapped));
}

/// A layer that samples the scene's image before anything has drawn into it this frame.
void ASceneReadBeforeAnythingDrawsIntoIt(Scene& scene)
{
    Drawn(append(scene, "screen_reader", { std::string(SpecTex_Default) }));
    Drawn(append(scene, "card", { "contract_picture" }));
}

/// The depth-tested models around the flat card in a scene sorted by depth, whose objects
/// reorder as the camera moves, and a layer after them that samples the scene's image.
void SortedByDepthWithALaterReader(Scene& scene)
{
    DepthTestedModelsAroundAFlatCard(scene);
    Drawn(append(scene, "screen_reader", { std::string(SpecTex_Default) }));
    scene.transparent_sorting = true;
}

void NothingToDraw(Scene&) {}

void NothingToDrawAndTheLastPictureKept(Scene& scene)
{
    scene.clearEnabled = false;
}

// --- Graphs built by hand ----------------------------------------------------------------

rg::TexNode::Desc TexDesc(const std::string& key)
{
    return rg::TexNode::Desc {
        .name = key,
        .key  = key,
        .type = IsSpecTex(key) ? rg::TexNode::TexType::Temp : rg::TexNode::TexType::Imported,
    };
}

void AddDraw(rg::RenderGraph& graph, const rg::DrawPass::Desc& draw)
{
    graph.addPass<rg::DrawPass>(
        "contract_draw", rg::PassNode::Type::CustomShader,
        [&draw](rg::RenderGraphBuilder& builder, rg::DrawPass::Desc& desc) {
            desc = draw;
            builder.write(builder.createTexNode(TexDesc(draw.output), true));
        });
}

using GraphStep = std::function<void(rg::RenderGraph&)>;

GraphStep AClear(std::string image, bool transparent = false)
{
    return [image, transparent](rg::RenderGraph& graph) {
        graph.addPass<rg::ClearPass>(
            "contract_clear", rg::PassNode::Type::Clear,
            [&](rg::RenderGraphBuilder& builder, rg::ClearPass::Desc& desc) {
                desc.result      = image;
                desc.transparent = transparent;
                builder.write(builder.createTexNode(TexDesc(image), true));
            });
    };
}

GraphStep ACopy(std::string source, std::string destination)
{
    return [source, destination](rg::RenderGraph& graph) {
        graph.addPass<rg::CopyPass>(
            "contract_copy", rg::PassNode::Type::Copy,
            [&](rg::RenderGraphBuilder& builder, rg::CopyPass::Desc& desc) {
                desc.src = source;
                desc.dst = destination;
                builder.read(builder.createTexNode(TexDesc(source)));
                builder.write(builder.createTexNode(TexDesc(destination), true));
            });
    };
}

/// A step of `type` whose payload is a clear whatever the type says.
GraphStep AClearPayloadAs(rg::PassNode::Type type)
{
    return [type](rg::RenderGraph& graph) {
        graph.addPass<rg::ClearPass>(
            "contract_step", type, [](rg::RenderGraphBuilder& builder, rg::ClearPass::Desc&) {
                builder.write(builder.createTexNode(TexDesc(std::string(SpecTex_Default)), true));
            });
    };
}

/// A step of `type` whose payload is a copy whatever the type says.
GraphStep ACopyPayloadAs(rg::PassNode::Type type)
{
    return [type](rg::RenderGraph& graph) {
        graph.addPass<rg::CopyPass>(
            "contract_step", type, [](rg::RenderGraphBuilder& builder, rg::CopyPass::Desc&) {
                builder.write(builder.createTexNode(TexDesc(std::string(SpecTex_Default)), true));
            });
    };
}

// --- Tests -------------------------------------------------------------------------------

TEST(ScenePassDescriptions, ClearsTakeTheSceneColourOrNothing)
{
    ExpectDescribed(AHiddenLayersEffectInput,
                    "clear 'clear effect input' -> _rt_effect_pingpong_a_contract 80x48 clear\n");
    Scene scene;
    Prepare(scene);
    target(scene, "_rt_contract_layer");
    rg::RenderGraph graph;
    AClear(std::string(SpecTex_Default))(graph);
    AClear("_rt_contract_layer", true)(graph);
    EXPECT_EQ(Described(scene, graph),
              "clear 'contract_clear' -> _rt_default 640x360 clear scene-colour\n"
              "clear 'contract_clear' -> _rt_contract_layer 80x48 clear\n");
}

TEST(ScenePassDescriptions, DepthTestedDrawsCarryDepthAndAFlatDrawBetweenThemSharesItOnceMerged)
{
    ExpectDescribed(DepthTestedModelsAroundAFlatCard,
                    "draw 'near_model' -> _rt_default 640x360 clear scene-colour\n"
                    "  node=near_model blend=normal cull=back depth-test=less-equal depth-write no-alpha textures=[contract_picture]\n"
                    "draw 'flat_card' -> _rt_default 640x360 load scene-colour\n"
                    "  node=flat_card blend=translucent no-alpha textures=[contract_picture,,_alias_contract,_alias_lightCookie] covers=[,contract_cover,,] border-slots=[2,3] cookie-slots=8\n"
                    "draw 'far_model' -> _rt_default 640x360 load scene-colour\n"
                    "  node=far_model blend=normal cull=back depth-test=less-equal depth-write no-alpha textures=[contract_picture]\n",
                    "draw 'near_model' -> _rt_default 640x360 clear scene-colour\n"
                    "  node=near_model blend=normal cull=back depth-test=less-equal depth-write no-alpha textures=[contract_picture]\n"
                    "draw 'flat_card' -> _rt_default 640x360 load scene-colour shares-depth\n"
                    "  node=flat_card blend=translucent no-alpha textures=[contract_picture,,_alias_contract,_alias_lightCookie] covers=[,contract_cover,,] border-slots=[2,3] cookie-slots=8\n"
                    "draw 'far_model' -> _rt_default 640x360 load scene-colour\n"
                    "  node=far_model blend=normal cull=back depth-test=less-equal depth-write no-alpha textures=[contract_picture]\n");
}

TEST(ScenePassDescriptions, CopiesCarryBothImagesAndAnImageOnlyACopyNamesTakesItsSourcesSize)
{
    ExpectDescribed(CopiesAndASnapshot,
                    "draw 'scene_card' -> _rt_default 640x360 clear scene-colour\n"
                    "  node=scene_card blend=translucent no-alpha textures=[contract_picture]\n"
                    "copy 'copy' from _rt_default 640x360 -> _rt_default_snapshot_0 640x360 dontcare snapshot\n"
                    "draw 'screen_blend' -> _rt_default 640x360 load scene-colour\n"
                    "  node=screen_blend blend=translucent no-alpha textures=[_rt_default_snapshot_0]\n"
                    "copy 'copy' from _rt_default 640x360 -> _rt_contract_auxiliary 320x180 dontcare\n"
                    "copy 'copy' from _rt_contract_auxiliary 320x180 -> _rt_contract_named_by_copy 320x180 dontcare\n"
                    "draw 'after_copies' -> _rt_default 640x360 load scene-colour\n"
                    "  node=after_copies blend=translucent no-alpha single-sample textures=[_rt_contract_named_by_copy]\n");
}

TEST(ScenePassDescriptions, StepsIntoTheSceneImageKeepItsDepthWhileVolumetricsReadIt)
{
    ExpectDescribed(VolumetricsReadingSceneDepth,
                    "clear 'clear scene before its first reader' -> _rt_default 640x360 clear scene-colour scene-depth\n"
                    "copy 'copy' from _rt_default 640x360 -> _rt_default_snapshot_0 640x360 dontcare snapshot\n"
                    "draw 'screen_reader' -> _rt_default 640x360 clear scene-colour scene-depth\n"
                    "  node=screen_reader blend=translucent no-alpha textures=[_rt_default_snapshot_0]\n"
                    "draw 'near_model' -> _rt_default 640x360 load scene-colour scene-depth\n"
                    "  node=near_model blend=normal cull=back depth-test=less-equal depth-write no-alpha textures=[contract_picture]\n"
                    "draw 'card' -> _rt_default 640x360 load scene-colour scene-depth\n"
                    "  node=card blend=translucent no-alpha textures=[contract_picture]\n"
                    "draw 'far_model' -> _rt_default 640x360 load scene-colour scene-depth\n"
                    "  node=far_model blend=normal cull=back depth-test=less-equal depth-write no-alpha textures=[contract_picture]\n"
                    "draw 'fog' -> _rt_default 640x360 load scene-colour scene-depth reads-scene-depth\n"
                    "  node=fog blend=translucent no-alpha textures=[contract_picture,_rt_volumetricsBack]\n");
}

TEST(ScenePassDescriptions, AMipmappedBufferRegeneratesLevelsBeforeEachReaderAndAfterItsLastWriter)
{
    ExpectDescribed(AMipmappedBufferWrittenReadAndWrittenAgain,
                    "draw 'first_writer' -> _rt_contract_mipmapped 80x48 clear mipmaps\n"
                    "  node=first_writer blend=translucent textures=[contract_picture]\n"
                    "draw 'reader' -> _rt_default 640x360 clear scene-colour\n"
                    "  node=reader blend=translucent no-alpha textures=[_rt_contract_mipmapped]\n"
                    "draw 'second_writer' -> _rt_contract_mipmapped 80x48 load mipmaps\n"
                    "  node=second_writer blend=translucent textures=[contract_picture]\n");
}

TEST(ScenePassDescriptions, TheSceneImageIsClearedBeforeAReaderThatComesFirst)
{
    ExpectDescribed(ASceneReadBeforeAnythingDrawsIntoIt,
                    "clear 'clear scene before its first reader' -> _rt_default 640x360 clear scene-colour\n"
                    "copy 'copy' from _rt_default 640x360 -> _rt_default_snapshot_0 640x360 dontcare snapshot\n"
                    "draw 'screen_reader' -> _rt_default 640x360 clear scene-colour\n"
                    "  node=screen_reader blend=translucent no-alpha textures=[_rt_default_snapshot_0]\n"
                    "draw 'card' -> _rt_default 640x360 load scene-colour\n"
                    "  node=card blend=translucent no-alpha textures=[contract_picture]\n");
}

TEST(ScenePassDescriptions, ASceneSortedByDepthGetsAConditionalClearForItsReaderAndSharesNoDepth)
{
    ExpectDescribed(SortedByDepthWithALaterReader,
                    "clear 'clear scene before its first reader' -> _rt_default 640x360 clear scene-colour conditional off\n"
                    "draw 'near_model' -> _rt_default 640x360 clear scene-colour owner=near_model\n"
                    "  node=near_model blend=normal cull=back depth-test=less-equal depth-write no-alpha textures=[contract_picture]\n"
                    "draw 'flat_card' -> _rt_default 640x360 load scene-colour owner=flat_card\n"
                    "  node=flat_card blend=translucent no-alpha textures=[contract_picture,,_alias_contract,_alias_lightCookie] covers=[,contract_cover,,] border-slots=[2,3] cookie-slots=8\n"
                    "draw 'far_model' -> _rt_default 640x360 load scene-colour owner=far_model\n"
                    "  node=far_model blend=normal cull=back depth-test=less-equal depth-write no-alpha textures=[contract_picture]\n"
                    "copy 'copy' from _rt_default 640x360 -> _rt_default_snapshot_0 640x360 dontcare owner=screen_reader snapshot\n"
                    "draw 'screen_reader' -> _rt_default 640x360 load scene-colour owner=screen_reader\n"
                    "  node=screen_reader blend=translucent no-alpha textures=[_rt_default_snapshot_0]\n");
}

TEST(ScenePassDescriptions, AnEmptySceneStillClearsOrKeepsItsImage)
{
    ExpectDescribed(NothingToDraw,
                    "clear 'empty scene output' -> _rt_default 640x360 clear scene-colour\n");
    ExpectDescribed(NothingToDrawAndTheLastPictureKept,
                    "clear 'empty scene output' -> _rt_default 640x360 load scene-colour\n");
    Scene scene;
    Prepare(scene);
    rg::RenderGraph onlyBookkeeping;
    AClearPayloadAs(rg::PassNode::Type::Virtual)(onlyBookkeeping);
    EXPECT_EQ(Described(scene, onlyBookkeeping),
              "clear 'empty scene output' -> _rt_default 640x360 clear scene-colour\n");
    Scene           withoutTargets;
    rg::RenderGraph graph;
    EXPECT_EQ(Described(withoutTargets, graph), "refused: the empty scene has no output target");
}

TEST(ScenePassDescriptions, ADrawCarriesEveryFieldItsGraphStepSets)
{
    Scene scene;
    Prepare(scene);
    target(scene, "_rt_contract_shadow_atlas", 64, 32);
    const auto owner = node("contract_owner");
    const auto model = node("contract_model", { "contract_picture" });
    model->Mesh()->AddMaterial(
        material("contract_second_material", { "contract_picture", "contract_mask" }));
    submesh(*model->Mesh(), 0);
    submesh(*model->Mesh(), 1);

    rg::DrawPass::Desc composite;
    composite.sort_owner               = owner.get();
    composite.reflection_pass          = true;
    composite.node                     = model.get();
    composite.visibility_node          = owner.get();
    composite.textures                 = { "contract_picture", "" };
    composite.output                   = std::string(SpecTex_Default);
    composite.camera_override          = "contract_camera";
    composite.submesh_index            = 1;
    composite.material_slot            = 1;
    composite.preserve_target_contents = true;
    composite.write_alpha              = false;
    composite.replace_target           = true;
    composite.samples                  = 4;
    composite.force_single_sample      = true;
    composite.alpha_rule               = AlphaBlendRule::SourceOver;
    composite.flip_winding             = true;
    composite.cull_override            = CullMode::Front;
    composite.depth_override =
        SceneDepthState { .test = true, .write = true, .compare = DepthCompare::GreaterEqual };

    rg::DrawPass::Desc caster;
    caster.node                     = model.get();
    caster.output                   = "_rt_contract_shadow_atlas";
    caster.depth_only               = true;
    caster.clear_depth_on_first_use = true;
    caster.depth_clear              = 0.5f;
    caster.depth_bias_slope         = 2.0f;
    caster.depth_bias_clamp         = 0.25f;
    caster.viewport_uv              = { 0.5f, 0.0f, 0.5f, 0.5f };
    caster.depth_override =
        SceneDepthState { .test = true, .write = true, .compare = DepthCompare::Greater };

    rg::RenderGraph graph;
    AddDraw(graph, composite);
    AddDraw(graph, caster);
    EXPECT_EQ(Described(scene, graph),
              "draw 'contract_second_material' -> _rt_default 640x360 load scene-colour samples=4 owner=contract_owner reflection\n"
              "  node=contract_model blend=off alpha=source-over cull=front depth-test=greater-equal depth-write no-alpha single-sample flipped seen-as=contract_owner camera=contract_camera slot=1 submesh=1 textures=[contract_picture,]\n"
              "draw 'contract_model' -> _rt_contract_shadow_atlas 64x32 clear\n"
              "  node=contract_model blend=off depth-test=greater depth-write depth-only clear-depth=0.5 no-alpha viewport=0.5,0,0.5,0.5 bias=2,0.25\n");
}

TEST(ScenePassDescriptions, AStepThatCannotBeDescribedRefusesTheGraphWithItsReason)
{
    Scene scene;
    Prepare(scene);
    target(scene, "_rt_contract_sizeless", 0, 0);
    const auto model = Drawn(node("contract_model"));
    const auto draw  = [&model](std::function<void(rg::DrawPass::Desc&)> adjust) -> GraphStep {
        return [&model, adjust](rg::RenderGraph& graph) {
            rg::DrawPass::Desc desc;
            desc.node   = model.get();
            desc.output = std::string(SpecTex_Default);
            adjust(desc);
            AddDraw(graph, desc);
        };
    };
    const std::string sizeless = "_rt_contract_sizeless";
    const std::string image    = std::string(SpecTex_Default);
    const struct {
        const char* name;
        GraphStep   step;
        const char* reason;
    } rows[] = {
        { "a draw of no node", draw([](rg::DrawPass::Desc& d) { d.node = nullptr; }),
          "a draw step has no mesh" },
        { "a draw of a submesh the mesh lacks",
          draw([](rg::DrawPass::Desc& d) { d.submesh_index = 3; }),
          "a draw step names a submesh that does not exist" },
        { "a draw from an empty material slot",
          draw([](rg::DrawPass::Desc& d) { d.material_slot = 3; }),
          "a draw step has no material" },
        { "a draw into an image with no size",
          draw([&sizeless](rg::DrawPass::Desc& d) { d.output = sizeless; }),
          "a draw step targets an image with no size" },
        { "a clear of an image with no size", AClear(sizeless),
          "a clear step targets an image with no size" },
        { "a copy from an image with no size", ACopy(sizeless, image),
          "a copy step reads an image with no size" },
        { "a copy into an image with no size", ACopy(image, sizeless),
          "a copy step targets an image with no size" },
        { "a clear step with a copy's payload", ACopyPayloadAs(rg::PassNode::Type::Clear),
          "a clear step has an unexpected shape" },
        { "a copy step with a clear's payload", AClearPayloadAs(rg::PassNode::Type::Copy),
          "a copy step has an unexpected shape" },
        { "a draw step with a clear's payload", AClearPayloadAs(rg::PassNode::Type::CustomShader),
          "a draw step has an unexpected shape" },
        { "a step of a kind the backend does not know",
          AClearPayloadAs(static_cast<rg::PassNode::Type>(9)),
          "the render graph contains a step the native renderer does not recognise" },
    };
    for (const auto& row : rows) {
        SCOPED_TRACE(row.name);
        rg::RenderGraph graph;
        row.step(graph);
        EXPECT_EQ(Described(scene, graph), std::string("refused: ") + row.reason);
    }
}

} // namespace
} // namespace graph_contract
