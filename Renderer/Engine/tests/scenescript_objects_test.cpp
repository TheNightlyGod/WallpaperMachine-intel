// What a property script's `thisObject` is (item 3 of the SceneScript behaviour list): the effect
// whose visibility the script decides, and the animation of the keyed setting the script sits on.
//
// Headless: scenes are loaded for their runtime only (support/script_scene.hpp).

#include "scenescript_scenes.hpp"

#include "Runtime/SceneRuntimeContext.hpp"
#include "Scene/Scene.h"

#include <gtest/gtest.h>
#include <fstream>

namespace
{
using namespace we_test;

std::string ModelOf(ScenePackage& package) { return package.AddImageModel("plain"); }

// An effect use whose visibility `source` decides.
Json ScriptedEffect(const std::string& effect_file, const std::string& source, bool initial = true)
{
    Json use = EffectUse(effect_file);
    use["visible"] = ScriptedValue(source, initial);
    return use;
}

constexpr const char* kPlaying = R"({"type":"mediaPlaybackChanged","state":1})";
constexpr const char* kStopped = R"({"type":"mediaPlaybackChanged","state":0})";

} // namespace

// ---- thisObject of an effect visibility script ------------------------------------------

TEST(ScriptEffectObject, WritingVisibleFromInitSwitchesTheEffectAndLeavesTheLayer)
{
    ScenePackage package;
    const auto   model  = ModelOf(package);
    const auto   effect = AddProbeEffect(package);
    Publish(package, { PlainImage(model, 1, "cover", {},
                                  { ScriptedEffect(effect, "export function init() { thisObject.visible = false; }") }) });

    ScriptScene scene(package);
    ASSERT_TRUE(scene.ok()) << scene.error();
    scene.Tick(2);
    EXPECT_EQ(scene.EffectVisibility(), std::vector<bool> { false });
    EXPECT_TRUE(scene.Visible("cover")) << "the layer is not the script's to hide";
    EXPECT_TRUE(scene.ScriptErrors().empty()) << Describe(scene.ScriptErrors());
}

TEST(ScriptEffectObject, WritingVisibleFromAMediaHandlerSwitchesTheEffectAndLeavesTheLayer)
{
    ScenePackage package;
    const auto   model  = ModelOf(package);
    const auto   effect = AddProbeEffect(package);
    const auto   source = Join({ "export function mediaPlaybackChanged(event) {",
                                 "  thisObject.visible = event.state === 1;",
                                 "}" });
    Publish(package, { PlainImage(model, 1, "cover", {}, { ScriptedEffect(effect, source) }) });

    ScriptScene scene(package);
    ASSERT_TRUE(scene.ok()) << scene.error();
    scene.Tick(2);
    // Without a player the scene hears nothing, so the effect stays as authored.
    EXPECT_EQ(scene.EffectVisibility(), std::vector<bool> { true });
    scene.runtime().SetMediaIntegrationEnabled(true);
    scene.runtime().DispatchMediaEventJson(kPlaying);
    scene.Tick();
    EXPECT_EQ(scene.EffectVisibility(), std::vector<bool> { true });
    scene.runtime().DispatchMediaEventJson(kStopped);
    scene.Tick();
    EXPECT_EQ(scene.EffectVisibility(), std::vector<bool> { false });
    EXPECT_TRUE(scene.Visible("cover"));
    scene.runtime().DispatchMediaEventJson(kPlaying);
    scene.Tick();
    EXPECT_EQ(scene.EffectVisibility(), std::vector<bool> { true });
    EXPECT_TRUE(scene.Visible("cover"));
}

TEST(ScriptEffectObject, WritingVisibleFromUpdateSwitchesTheEffect)
{
    ScenePackage package;
    const auto   model  = ModelOf(package);
    const auto   effect = AddProbeEffect(package);
    const auto   source = Join({ "var ticks = 0;",
                                 "export function update() {",
                                 "  ticks += 1;",
                                 "  thisObject.visible = ticks < 3;",
                                 "}" });
    Publish(package, { PlainImage(model, 1, "cover", {}, { ScriptedEffect(effect, source) }) });

    ScriptScene scene(package);
    ASSERT_TRUE(scene.ok()) << scene.error();
    scene.Tick(1);
    EXPECT_EQ(scene.EffectVisibility(), std::vector<bool> { true });
    scene.Tick(3);
    EXPECT_EQ(scene.EffectVisibility(), std::vector<bool> { false });
    EXPECT_TRUE(scene.Visible("cover"));
}

TEST(ScriptEffectObject, AnEffectScriptDoesNotShowALayerAPropertyHid)
{
    ScenePackage package;
    const auto   model  = ModelOf(package);
    const auto   effect = AddProbeEffect(package);
    // The effect is hidden by the script; the layer by the property; neither undoes the other.
    Publish(package,
            { PlainImage(model, 1, "cover", { { "visible", PropertyBinding("shown", false) } },
                         { ScriptedEffect(effect, "export function init() { thisObject.visible = true; }", false) }) },
            { { "shown", BoolProperty(false) } });

    ScriptScene scene(package);
    ASSERT_TRUE(scene.ok()) << scene.error();
    scene.Tick(2);
    EXPECT_FALSE(scene.Visible("cover")) << "the property that hid the layer still decides";
    EXPECT_EQ(scene.EffectVisibility(), std::vector<bool> { true });

    ASSERT_TRUE(scene.SetProperty("shown", true));
    scene.Tick();
    EXPECT_TRUE(scene.Visible("cover"));
    EXPECT_EQ(scene.EffectVisibility(), std::vector<bool> { true });
}

TEST(ScriptEffectObject, ASecondEffectIsNotTheOneTheScriptSwitches)
{
    ScenePackage package;
    const auto   model  = ModelOf(package);
    const auto   effect = AddProbeEffect(package);
    Publish(package, { PlainImage(model, 1, "cover", {},
                                  { EffectUse(effect),
                                    ScriptedEffect(effect, "export function init() { thisObject.visible = false; }") }) });

    ScriptScene scene(package);
    ASSERT_TRUE(scene.ok()) << scene.error();
    scene.Tick(2);
    EXPECT_EQ(scene.EffectVisibility(), (std::vector<bool> { true, false }));
}

// ---- thisObject of a script on a keyed setting -------------------------------------------

TEST(ScriptEffectObject, GetEffectByNameAnswersTheLastOfTwins)
{
    ScenePackage package;
    const auto model = ModelOf(package);
    const auto effect = AddProbeEffect(package);
    Json first = EffectUse(effect), last = EffectUse(effect);
    first["name"] = last["name"] = "twins";
    first["visible"] = ScriptedValue(
        "export function init(value) { thisLayer.getEffect('twins').visible = false; return value; }", true);
    Publish(package, { PlainImage(model, 1, "cover", {}, { first, last }) });
    ScriptScene scene(package);
    ASSERT_TRUE(scene.ok()) << scene.error();
    scene.Tick(2);
    EXPECT_EQ(scene.EffectVisibility(), (std::vector<bool> { true, false }));
    EXPECT_TRUE(scene.ScriptErrors().empty()) << Describe(scene.ScriptErrors());
}

TEST(ScriptEffectObject, WritingOriginOnAnEffectLeavesTheLayer)
{
    ScenePackage package;
    const auto model = ModelOf(package);
    const auto effect = AddProbeEffect(package);
    Publish(package, { PlainImage(model, 1, "cover", {}, {
        ScriptedEffect(effect, "export function init(value) { thisObject.origin = new Vec3(9,9,9); return value; }") }) });
    ScriptScene scene(package);
    ASSERT_TRUE(scene.ok()) << scene.error();
    scene.Tick(2);
    EXPECT_EQ(scene.Origin("cover"), (std::array<float, 3> { 128, 72, 0 }));
    EXPECT_TRUE(scene.ScriptErrors().empty()) << Describe(scene.ScriptErrors());
}

TEST(ScriptEffectObject, AnUnnamedInstanceDoesNotBorrowTheEffectFileTitle)
{
    ScenePackage package;
    const auto model = ModelOf(package);
    const auto effect = AddProbeEffect(package);
    Publish(package, { PlainImage(model, 1, "cover", {}, { ScriptedEffect(effect, R"JS(
export function init(value) {
  if (thisObject.name !== '' || thisLayer.getEffect('probe_effect') !== null || thisLayer.getEffect('') !== null)
    throw new Error('unnamed effects do not use the file title as a script name');
  return value;
}
)JS") }) });
    ScriptScene scene(package);
    ASSERT_TRUE(scene.ok()) << scene.error();
    scene.Tick(2);
    EXPECT_TRUE(scene.ScriptErrors().empty()) << Describe(scene.ScriptErrors());
}

TEST(ScriptEffectObject, GetMaterialByNameAndEmptyString)
{
    ScenePackage package;
    const auto model = ModelOf(package);
    const auto effect = AddProbeEffect(package);
    const Json material = Json::parse(std::ifstream(package.root() / "materials/probe_effect.json"));
    package.PutJson("materials/second.json", material);
    package.PutJson(effect, { { "name", "two passes" }, { "passes", Json::array({
        { { "material", "materials/probe_effect.json" } }, { { "material", "materials/second.json" } } }) } });
    Publish(package, { PlainImage(model, 1, "cover", {}, { ScriptedEffect(effect, R"JS(
export function init(value) {
  var fx = thisObject;
  if (fx.getMaterial('materials/probe_effect.json') !== fx.getMaterial(0) ||
      fx.getMaterial('materials/second.json') !== fx.getMaterial(1) ||
      fx.getMaterial('') !== fx.getMaterial(1) || fx.getMaterial('missing') !== null)
    throw new Error('material lookup did not resolve the pass');
  fx.getMaterial('materials/probe_effect.json').setConstant('flag', 7);
  return value;
}
)JS") }) });
    ScriptScene scene(package);
    ASSERT_TRUE(scene.ok()) << scene.error();
    scene.Tick(2);
    EXPECT_EQ(scene.EffectConstant(0, "g_Flag"), (std::vector<float> { 7 }));
    EXPECT_TRUE(scene.ScriptErrors().empty()) << Describe(scene.ScriptErrors());
}

TEST(ScriptEffectObject, ExecuteMaterialFunctionQueuesTheClear)
{
    ScenePackage package;
    const auto model = ModelOf(package);
    const auto effect = AddProbeEffect(package);
    package.PutJson(effect, {
        { "name", "clear function" },
        { "fbos", Json::array({
            { { "name", "_rt_First" }, { "format", "rgba8888" }, { "clear", "0.25 0.5 0.75 1" } },
            { { "name", "_rt_Second" }, { "format", "rgba8888" } } }) },
        { "functions", { { "clearSecond", { { "action", "clear" }, { "fbos", Json::array({ "_rt_Second" }) } } } } },
        { "passes", Json::array({ { { "material", "materials/probe_effect.json" } } }) } });
    Publish(package, { PlainImage(model, 1, "cover", {}, { ScriptedEffect(effect, R"JS(
export function init(value) {
  thisObject.executeMaterialFunction('missing');
  thisObject.executeMaterialFunction('clearSecond');
  return value;
}
)JS") }) });
    ScriptScene scene(package);
    ASSERT_TRUE(scene.ok()) << scene.error();
    scene.Tick(2);
    EXPECT_TRUE(scene.ScriptErrors().empty()) << Describe(scene.ScriptErrors());
    ASSERT_EQ(scene.scene().pending_effect_clears.size(), 1u);
    EXPECT_EQ(scene.scene().pending_effect_clears.front().color, (std::array<float, 4> { 0.25f, 0.5f, 0.75f, 1 }));
}

TEST(ScriptEffectObject, SetMaterialPropertyConvertsDegreesAndWritesVectors)
{
    ScenePackage package;
    const auto model = ModelOf(package);
    const auto effect = AddProbeEffect(package);
    package.PutJson(effect, { { "name", "two property passes" }, { "passes", Json::array({
        { { "material", "materials/probe_effect.json" } }, { { "material", "materials/probe_effect.json" } } }) } });
    package.AddShader("harness_probe", StandardVertexShader(), R"GLSL(
varying vec2 v_TexCoord;
uniform sampler2D g_Texture0;
uniform vec3 g_Tint; // {"material":"tint","default":"1 1 1"}
uniform vec2 g_Pair; // {"material":"pair","default":"0 0"}
uniform float g_Dir; // {"material":"dir","default":0,"conversion":"rad2deg"}
uniform int g_Count; // {"material":"count","default":0}
void main() { gl_FragColor = vec4(g_Tint + vec3(g_Pair, g_Dir + float(g_Count)), 1.0); }
)GLSL");
    Publish(package, { PlainImage(model, 1, "cover", {}, { ScriptedEffect(effect, R"JS(
export function init(value) {
  thisObject.setMaterialProperty('dir', 180);
  thisObject.setMaterialProperty('count', -2.7);
  thisObject.setMaterialProperty('tint', new Vec3(0.2, 0.4, 0.6));
  thisObject.setMaterialProperty('pair', new Vec2(-1, 2));
  thisObject.setMaterialProperty('missing', 9);
  return value;
}
)JS") }) });
    ScriptScene scene(package);
    ASSERT_TRUE(scene.ok()) << scene.error();
    scene.Tick(2);
    EXPECT_TRUE(scene.ScriptErrors().empty()) << Describe(scene.ScriptErrors());
    const auto direction = scene.EffectConstant(0, "g_Dir");
    ASSERT_EQ(direction.size(), 1u);
    EXPECT_NEAR(direction[0], kPi, 1e-6);
    // Material aliases retain float storage even when their shader declares int;
    // WE's constant buffer also receives the float's raw bits in that case.
    EXPECT_EQ(scene.EffectConstant(0, "g_Count"), (std::vector<float> { -2.7f }));
    EXPECT_EQ(scene.EffectConstant(0, "g_Tint"), (std::vector<float> { 0.2f, 0.4f, 0.6f }));
    EXPECT_EQ(scene.EffectConstant(0, "g_Pair"), (std::vector<float> { -1, 2 }));
    EXPECT_EQ(scene.EffectConstant(0, "g_Dir", 1), direction);
    EXPECT_EQ(scene.EffectConstant(0, "g_Tint", 1), (std::vector<float> { 0.2f, 0.4f, 0.6f }));
}

namespace
{
// A layer whose origin slides on an animation the layer's own scripts may reach, and whose
// effect has a keyed shader constant driven by `source`.
struct SlidingLayer {
    explicit SlidingLayer(ScenePackage& package, const std::string& source, const std::string& origin_name,
                          bool keyed_constant = true)
    {
        const auto model  = ModelOf(package);
        const auto effect = AddProbeEffect(package);
        Json       tint   = ScriptedValue(source, "0 0 0");
        if (keyed_constant) tint["animation"] = Keyed({ 0, 0, 0 }, { 60, 60, 60 });
        Json origin = { { "value", "100 72 0" }, { "animation", Keyed({ 100, 72, 0 }, { 200, 72, 0 }, origin_name) } };
        Publish(package, { PlainImage(model, 1, "slider", { { "origin", origin } },
                                      { EffectUse(effect, { { "tint", tint } }) }) });
    }
};
} // namespace

TEST(ScriptKeyedSettingObject, GetAnimationWithoutANameIsTheSettingsOwnAnimation)
{
    ScenePackage package;
    const auto   source = Join({ "export function init() { thisObject.getAnimation().play(); }",
                                 "export function update() { return thisObject.getAnimation().getFrame(); }" });
    SlidingLayer layer(package, source, "");

    ScriptScene scene(package);
    ASSERT_TRUE(scene.ok()) << scene.error();
    scene.Tick(21);
    const auto tint = scene.EffectConstant(0, "g_Tint");
    ASSERT_EQ(tint.size(), 3u);
    // 30 fps on a 1/60 s tick: half a frame per tick, from the tick after the script started it.
    EXPECT_NEAR(tint[0], 10.0f, 0.51f);
    EXPECT_EQ(tint[0], tint[1]);
    EXPECT_EQ(tint[0], tint[2]);
    // The layer's own slide was not the animation the script played.
    EXPECT_FLOAT_EQ(scene.Origin("slider")[0], 100.0f);
    EXPECT_TRUE(scene.ScriptErrors().empty()) << Describe(scene.ScriptErrors());
}

TEST(ScriptKeyedSettingObject, ANamedLookupStillFindsTheLayersAnimationByName)
{
    ScenePackage package;
    const auto   source = Join({ "export function init() { thisObject.getAnimation('slide').play(); }",
                                 "export function update() { return thisObject.getAnimation().getFrame(); }" });
    SlidingLayer layer(package, source, "slide");

    ScriptScene scene(package);
    ASSERT_TRUE(scene.ok()) << scene.error();
    scene.Tick(21);
    EXPECT_GT(scene.Origin("slider")[0], 100.0f) << "the named slide plays";
    // The constant's own clock was never started.
    const auto tint = scene.EffectConstant(0, "g_Tint");
    ASSERT_EQ(tint.size(), 3u);
    EXPECT_FLOAT_EQ(tint[0], 0.0f);
}

TEST(ScriptKeyedSettingObject, ASettingWithoutAnAnimationFindsTheLayersFirstUnnamedOne)
{
    ScenePackage package;
    const auto   source = Join({ "export function init() { thisObject.getAnimation().play(); }",
                                 "export function update(value) { return value; }" });
    SlidingLayer layer(package, source, "", false);

    ScriptScene scene(package);
    ASSERT_TRUE(scene.ok()) << scene.error();
    scene.Tick(21);
    EXPECT_GT(scene.Origin("slider")[0], 100.0f) << "the layer's unnamed animation plays";
    EXPECT_TRUE(scene.ScriptErrors().empty()) << Describe(scene.ScriptErrors());
}

// ---- writable layer names (setter 0x1401A4D00, decompiles/A-7e.md) --------------------------

TEST(ScriptLayerNames, ARenamedLayerIsFoundByItsNewNameOnly)
{
    ScenePackage package;
    const auto   model  = ModelOf(package);
    const auto   source = Join({ "var done = false, results = [0, 0, 0];",
                                 "export function update(value) {",
                                 "  if (!done) {",
                                 "    done = true;",
                                 "    var a = thisScene.getLayer('a'), b = thisScene.getLayer('b');",
                                 "    a.name = 'renamed';",
                                 "    results[0] = thisScene.getLayer('renamed') === a && thisScene.getLayer('a') !== a &&",
                                 "                 a.name === 'renamed' ? 1 : 0;",
                                 "    b.name = 'renamed';",
                                 "    results[1] = thisScene.getLayer('renamed') === a && b.name === 'renamed' ? 1 : 0;",
                                 "    a.name = 'a';",
                                 "    results[2] = thisScene.getLayer('a') === a && thisScene.getLayer('renamed') === b ? 1 : 0;",
                                 "  }",
                                 "  thisLayer.origin = new Vec3(results[0], results[1], results[2]);",
                                 "  return 1;",
                                 "}" });
    Publish(package, { PlainImage(model, 1, "a"), PlainImage(model, 2, "b"),
                       PlainImage(model, 3, "driver", { { "alpha", ScriptedValue(source, 1.0) } }) });

    ScriptScene scene(package);
    ASSERT_TRUE(scene.ok()) << scene.error();
    scene.Tick(2);
    const auto origin = scene.Origin("driver");
    EXPECT_FLOAT_EQ(origin[0], 1.0f) << "found by the new name, not the old";
    EXPECT_FLOAT_EQ(origin[1], 1.0f) << "the first layer in order with a name wins";
    EXPECT_FLOAT_EQ(origin[2], 1.0f) << "renaming back";
    EXPECT_TRUE(scene.ScriptErrors().empty()) << Describe(scene.ScriptErrors());
}

namespace
{
// A layer whose effect's `flag` constant is keyed from 1 down to 0 (start-paused, played once)
// and carries `source`, a script that exports no `update`.
void KeyedFlagLayer(ScenePackage& package, const std::string& source)
{
    const auto model  = ModelOf(package);
    const auto effect = AddProbeEffect(package);
    Json       flag   = ScriptedValue(source, 0.0);
    Json       keyed  = Keyed({ 1 }, { 0 });
    keyed["options"]["mode"] = "single";
    flag["animation"]        = keyed;
    Publish(package, { PlainImage(model, 1, "cover", {}, { EffectUse(effect, { { "flag", flag } }) }) });
}
} // namespace

TEST(ScriptKeyedSettingObject, AHandlerOnlyScriptPlaysTheConstantsOwnTimeline)
{
    // A cover cross-fade: the blend amount rests on its first key and a new cover plays it
    // down to the last. The script exports no `update`, so the timeline stays the value and
    // the script only starts it.
    ScenePackage package;
    KeyedFlagLayer(package, Join({ "export function mediaThumbnailChanged(event) {",
                                   "  thisObject.getAnimation().play();",
                                   "}" }));

    ScriptScene scene(package);
    ASSERT_TRUE(scene.ok()) << scene.error();
    scene.Tick(2);
    EXPECT_FLOAT_EQ(scene.EffectConstant(0, "g_Flag").at(0), 1.0f) << "start-paused on its first key";
    scene.runtime().SetMediaIntegrationEnabled(true);
    scene.runtime().DispatchMediaEventJson(
        R"({"type":"mediaThumbnailChanged","hasThumbnail":true,"primaryColor":[1,0,0]})");
    // 30 fps on a 1/60 s tick: half a frame per tick, from the tick after the handler ran.
    scene.Tick(61);
    EXPECT_NEAR(scene.EffectConstant(0, "g_Flag").at(0), 0.5f, 0.02f) << "halfway along the curve";
    scene.Tick(120);
    EXPECT_FLOAT_EQ(scene.EffectConstant(0, "g_Flag").at(0), 0.0f) << "held on its last key";
    EXPECT_TRUE(scene.ScriptErrors().empty()) << Describe(scene.ScriptErrors());
}

TEST(ScriptKeyedSettingObject, AnInitOnlyScriptPlaysTheConstantsOwnTimeline)
{
    // Wallpaper Engine 2.8 draws a probe opacity keyed this way at its last key, and at its
    // first without the script (captured 2026-10-30).
    ScenePackage package;
    KeyedFlagLayer(package, "export function init() { thisObject.getAnimation().play(); }");

    ScriptScene scene(package);
    ASSERT_TRUE(scene.ok()) << scene.error();
    scene.Tick(61);
    EXPECT_NEAR(scene.EffectConstant(0, "g_Flag").at(0), 0.5f, 0.02f);
    scene.Tick(120);
    EXPECT_FLOAT_EQ(scene.EffectConstant(0, "g_Flag").at(0), 0.0f);
    EXPECT_TRUE(scene.ScriptErrors().empty()) << Describe(scene.ScriptErrors());
}

// ---- effect material constant scripts and direct IEffect properties -----------------------

TEST(ScriptEffectObject, EffectConstantScriptReceivesEffectAsThisObjectAndWritesDirectProperties)
{
    ScenePackage package;
    const auto   model  = ModelOf(package);
    const auto   effect = AddProbeEffect(package);
    package.PutJson(effect, { { "name", "two property passes" }, { "passes", Json::array({
        { { "material", "materials/probe_effect.json" } },
        { { "material", "materials/probe_effect.json" } } }) } });
    package.AddShader("harness_probe", StandardVertexShader(), R"GLSL(
varying vec2 v_TexCoord;
uniform sampler2D g_Texture0;
uniform float g_Flag; // {"material":"flag","default":1}
uniform vec3 g_Tint; // {"material":"tint","default":"1 1 1"}
uniform vec2 g_Scale; // {"material":"scale","default":"1 1"}
uniform float g_Dir; // {"material":"dir","default":0,"conversion":"rad2deg"}
void main() { gl_FragColor = vec4(g_Tint + vec3(g_Scale, g_Flag + g_Dir), 1.0); }
)GLSL");
    // A script on an effect's constant binds `thisObject` to the effect, not the layer: writing
    // `scale`, `flag`, `tint`, `dir` and `visible` through `thisObject` updates the effect's
    // shader constants and visibility across passes without touching the layer's transform.
    Json flag = ScriptedValue(R"JS(
var saved;
export function init(value) {
  saved = thisObject;
  if (thisObject !== thisLayer.getEffect(0)) throw new Error('expected effect as thisObject');
  if (thisObject.flag !== 2) throw new Error('expected initial flag=2, got ' + thisObject.flag);
  return value;
}
export function applyUserProperties(changed) {
  saved.flag = 0;
  saved.tint = new Vec3(0.25, 0.5, 0.75);
  saved.scale = new Vec2(0.03, 0.04);
  saved.dir = 180;
  if (Math.abs(saved.dir - 180) > 1e-3) throw new Error('expected rad2deg round-trip 180, got ' + saved.dir);
  if (saved.flag !== 0) throw new Error('expected updated flag=0, got ' + saved.flag);
  saved.visible = false;
  saved.customNote = 'kept';
  if (saved.customNote !== 'kept') throw new Error('expected custom property stored on effect');
}
)JS", 2.0);
    Publish(package, { PlainImage(model, 1, "cover", { { "scale", "1 1 1" } },
                                  { EffectUse(effect, { { "flag", flag } }) }) });

    ScriptScene scene(package);
    ASSERT_TRUE(scene.ok()) << scene.error();
    scene.Tick(2);
    EXPECT_TRUE(scene.ScriptErrors().empty()) << Describe(scene.ScriptErrors());
    EXPECT_EQ(scene.EffectConstant(0, "g_Flag"), (std::vector<float> { 0.0f }));
    EXPECT_EQ(scene.EffectConstant(0, "g_Tint"), (std::vector<float> { 0.25f, 0.5f, 0.75f }));
    EXPECT_EQ(scene.EffectConstant(0, "g_Scale"), (std::vector<float> { 0.03f, 0.04f }));
    ASSERT_EQ(scene.EffectConstant(0, "g_Dir").size(), 1u);
    EXPECT_NEAR(scene.EffectConstant(0, "g_Dir")[0], kPi, 1e-5);
    EXPECT_EQ(scene.EffectConstant(0, "g_Flag", 1), (std::vector<float> { 0.0f }));
    EXPECT_EQ(scene.EffectVisibility(), std::vector<bool> { false });
    EXPECT_TRUE(scene.Visible("cover")) << "toggling thisObject.visible leaves the layer visible";
    EXPECT_EQ(scene.Scale("cover"), (std::array<float, 3> { 1, 1, 1 }))
        << "writing thisObject.scale updates the effect uniform and leaves the layer scale untouched";
}

TEST(ScriptEffectObject, SharedListenerCapturesEffectThisObjectAndUpdatesShaderConstant)
{
    ScenePackage package;
    const auto   model  = ModelOf(package);
    const auto   effect = AddProbeEffect(package);
    // Mirrors shared event-dispatcher libraries (e.g. NSL): a helper registers a listener
    // capturing `thisObject` during an effect constant's `init`, then dispatches a new stage
    // value during `applyUserProperties` / property changes.
    Json helper = ScriptedValue(R"JS(
shared.listeners = [];
shared.register = function (cb) {
  shared.listeners.push({ thisObject: thisObject, cb: cb });
};
shared.dispatch = function (v) {
  for (var i = 0; i < shared.listeners.length; ++i) {
    shared.listeners[i].cb(v, shared.listeners[i]);
  }
};
export function applyUserProperties(changed) {
  shared.dispatch(engine.userProperties.stage_val);
}
export function init() { return false; }
)JS", false);
    Json flag = ScriptedValue(R"JS(
export function init(value) {
  shared.register(function (v, listener) { listener.thisObject.flag = v; });
  return value;
}
)JS", 2.0);
    Publish(package, {
        PlainImage(model, 1, "bus", { { "visible", helper } }),
        PlainImage(model, 2, "post", {}, { EffectUse(effect, { { "flag", flag } }) })
    }, { { "stage_val", SliderProperty(0.0, 0.0, 4.0) } });

    ScriptScene scene(package);
    ASSERT_TRUE(scene.ok()) << scene.error();
    scene.Tick(2);
    EXPECT_TRUE(scene.ScriptErrors().empty()) << Describe(scene.ScriptErrors());
    EXPECT_EQ(scene.EffectConstant(0, "g_Flag"), (std::vector<float> { 0.0f }));

    ASSERT_TRUE(scene.SetProperty("stage_val", 3.0));
    scene.Tick(2);
    EXPECT_TRUE(scene.ScriptErrors().empty()) << Describe(scene.ScriptErrors());
    EXPECT_EQ(scene.EffectConstant(0, "g_Flag"), (std::vector<float> { 3.0f }));
}

TEST(ScriptKeyedSettingObject, KeyedEffectConstantStillAllowsDirectEffectPropertyWrites)
{
    ScenePackage package;
    const auto   model  = ModelOf(package);
    const auto   effect = AddProbeEffect(package);
    Json         flag   = ScriptedValue(R"JS(
export function init(value) {
  thisObject.getAnimation().play();
  thisObject.tint = new Vec3(0.2, 0.4, 0.6);
  return value;
}
)JS", 0.0);
    Json keyed = Keyed({ 1 }, { 0 });
    keyed["options"]["mode"] = "single";
    flag["animation"]        = keyed;
    Publish(package, { PlainImage(model, 1, "cover", {}, { EffectUse(effect, { { "flag", flag } }) }) });

    ScriptScene scene(package);
    ASSERT_TRUE(scene.ok()) << scene.error();
    scene.Tick(61);
    EXPECT_TRUE(scene.ScriptErrors().empty()) << Describe(scene.ScriptErrors());
    EXPECT_NEAR(scene.EffectConstant(0, "g_Flag").at(0), 0.5f, 0.02f);
    EXPECT_EQ(scene.EffectConstant(0, "g_Tint"), (std::vector<float> { 0.2f, 0.4f, 0.6f }));
}

TEST(ScriptEffectObject, ParticleOverrideScriptReceivesParticleInstanceAsThisObject)
{
    ScenePackage package;
    package.AddShader("genericparticle", StandardVertexShader(), R"GLSL(
varying vec2 v_TexCoord;
void main() { gl_FragColor = vec4(1.0, 1.0, 1.0, 1.0); }
)GLSL");
    package.PutJson("particles/probe.json", {
        { "material", "materials/probe.json" },
        { "maxcount", 10 },
        { "emitter", Json::array({ { { "name", "boxrandom" }, { "rate", 1.0 } } }) },
        { "renderer", Json::array({ { { "name", "sprite" } } }) }
    });
    package.PutJson("materials/probe.json", {
        { "passes", Json::array({ { { "shader", "genericparticle" }, { "blending", "translucent" } } }) }
    });
    Json count = ScriptedValue(R"JS(
export function init(value) {
  if (thisObject !== thisLayer.instance) throw new Error('expected particle instance as thisObject');
  return value;
}
export function applyUserProperties(changed) {
  thisObject.count = 0.25;
  thisObject.rate = 2.5;
}
)JS", 1.0);
    Json particle = {
        { "id", 1 },
        { "name", "stars" },
        { "origin", "64 64 0" },
        { "scale", "1 1 1" },
        { "angles", "0 0 0" },
        { "particle", "particles/probe.json" },
        { "instanceoverride", { { "count", count } } }
    };
    Publish(package, { particle });

    ScriptScene scene(package);
    ASSERT_TRUE(scene.ok()) << scene.error();
    scene.Tick(2);
    EXPECT_TRUE(scene.ScriptErrors().empty()) << Describe(scene.ScriptErrors());
    const auto actual_count = scene.runtime().ParticleInstanceValue("stars", "count");
    const auto actual_rate  = scene.runtime().ParticleInstanceValue("stars", "rate");
    ASSERT_TRUE(actual_count.has_value());
    ASSERT_TRUE(actual_rate.has_value());
    EXPECT_FLOAT_EQ(static_cast<float>(actual_count->at(0)), 0.25f);
    EXPECT_FLOAT_EQ(static_cast<float>(actual_rate->at(0)), 2.5f);
}

TEST(ScriptEffectObject, ParallaxDepthHandlerOnlyScriptReceivesVec2EvenWhenBoundToScalarProperty)
{
    ScenePackage package;
    const auto   model = ModelOf(package);
    Json         plain = ScriptedValue(R"JS(
var orig;
export function init(value) {
  orig = value.copy();
  return value;
}
export function applyUserProperties(changed) {
  thisLayer.parallaxDepth = new Vec2(orig.x * engine.userProperties.strength, orig.y * engine.userProperties.strength);
}
)JS", "-2.0 -1.5");
    Json bound = ScriptedValue(R"JS(
var orig;
export function init(value) {
  orig = value.copy();
  return value;
}
export function applyUserProperties(changed) {
  thisLayer.parallaxDepth = new Vec2(orig.x * engine.userProperties.strength, orig.y * engine.userProperties.strength);
}
)JS", "-0.5 -0.5");
    bound["user"] = "depth_slider";
    Publish(package, {
        PlainImage(model, 1, "sky", { { "parallaxDepth", plain } }),
        PlainImage(model, 2, "anchor", { { "parallaxDepth", bound } })
    }, {
        { "strength", SliderProperty(0.5, 0.0, 2.0) },
        { "depth_slider", SliderProperty(-0.4, -2.0, 2.0) }
    });

    ScriptScene scene(package);
    ASSERT_TRUE(scene.ok()) << scene.error();
    scene.Tick(2);
    EXPECT_TRUE(scene.ScriptErrors().empty()) << Describe(scene.ScriptErrors());
    const auto sky_depth = scene.ParallaxDepth("sky");
    EXPECT_NEAR(sky_depth[0], -1.0f, 1e-4f);
    EXPECT_NEAR(sky_depth[1], -0.75f, 1e-4f);
    const auto anchor_depth = scene.ParallaxDepth("anchor");
    EXPECT_NEAR(anchor_depth[0], -0.2f, 1e-4f);
    EXPECT_NEAR(anchor_depth[1], -0.2f, 1e-4f);

    ASSERT_TRUE(scene.SetProperty("strength", 2.0));
    scene.Tick(1);
    EXPECT_TRUE(scene.ScriptErrors().empty()) << Describe(scene.ScriptErrors());
    const auto sky_after = scene.ParallaxDepth("sky");
    EXPECT_NEAR(sky_after[0], -4.0f, 1e-4f);
    EXPECT_NEAR(sky_after[1], -3.0f, 1e-4f);
}

// ---- thisObject of a script on a layer's own material constant --------------------------

namespace
{
// An image model whose own material (not an effect pass) draws through a shader that declares
// the material constants `background_color` (vec3) and `Zoom` (float), with `constants` as the
// pass's `constantshadervalues`. Returns the path `PlainImage` takes.
std::string AddScriptedMaterialModel(ScenePackage& package, const Json& constants)
{
    package.InstallStandardAssets();
    package.AddShader("harness_material", StandardVertexShader(), R"GLSL(
varying vec2 v_TexCoord;
uniform sampler2D g_Texture0;
uniform vec4 g_Color4;
uniform vec3 g_Background; // {"material":"background_color","default":"1 1 1","type":"color"}
uniform float g_Zoom; // {"material":"Zoom","default":0.65}
void main() {
    vec4 texel = texSample2D(g_Texture0, v_TexCoord);
    gl_FragColor = vec4(texel.rgb * g_Background * g_Zoom, texel.a) * g_Color4;
}
)GLSL");
    package.PutJson("materials/scripted_material.json",
                    { { "passes", Json::array({ { { "shader", "harness_material" },
                                                   { "textures", Json::array({ "util/white" }) },
                                                   { "blending", "translucent" },
                                                   { "cullmode", "nocull" },
                                                   { "depthtest", "disabled" },
                                                   { "depthwrite", "disabled" },
                                                   { "constantshadervalues", constants } } }) } });
    package.PutJson("models/scripted_material.json",
                    { { "material", "materials/scripted_material.json" }, { "autosize", false } });
    return "models/scripted_material.json";
}

constexpr const char* kMaterialColorScript = R"JS(
let custom = false;
const fallback = new Vec3(0.75, 0.5, 1);
let chosen = fallback.copy();
function check(ok, msg) { if (!ok) throw new Error(msg); }
export function applyUserProperties(userProperties) {
  if (userProperties.custom_colors != undefined) custom = userProperties.custom_colors;
  if (userProperties.schemecolor != undefined) chosen = userProperties.schemecolor;
  thisObject.background_color = custom ? chosen.copy() : fallback.copy();
  check(thisObject.background_color instanceof Vec3, 'expected the constant back as a Vec3');
  check(thisObject.name === thisLayer.name, 'names the material lacks reach the layer');
  check('background_color' in thisObject, 'a declared constant is in thisObject');
  check(!('not_a_constant' in thisObject), 'an undeclared name is not in thisObject');
  thisObject.origin = new Vec3(64, 32, 0);
}
)JS";

constexpr const char* kMaterialZoomScript = R"JS(
export function applyUserProperties(userProperties) {
  if (userProperties.depth !== undefined) thisObject.Zoom = 0.5 + userProperties.depth;
}
)JS";

constexpr const char* kVoidUpdateMaterialScript = R"JS(
let calls = 0;
export function update(value) {
  calls += 1;
  if (calls === 1) {
    if (Math.abs(thisObject.g_Zoom - 0.65) > 1e-4) throw new Error('expected default g_Zoom');
    thisObject.g_Zoom = 0.85;
    thisObject.background_color = new Vec3(0.25, 0.5, 0.75);
  } else if (Math.abs(value.x - 0.25) > 1e-4) {
    throw new Error('expected retained value on next update: ' + value.x);
  }
}
)JS";

void PublishScriptedMaterialScene(ScenePackage& package)
{
    Json       background = ScriptedValue(kMaterialColorScript, "0.75 0.5 1");
    Json       zoom       = ScriptedValue(kMaterialZoomScript, 0.65);
    const auto model      = AddScriptedMaterialModel(package, { { "background_color", background }, { "Zoom", zoom } });
    Publish(package, { PlainImage(model, 1, "backdrop") },
            { { "custom_colors", BoolProperty(false) },
              { "schemecolor", ColorProperty("0.25 0.5 1") },
              { "depth", SliderProperty(0.25, 0.0, 1.0) } });
}

void ExpectBackdropColor(ScriptScene& scene, const std::vector<float>& expected)
{
    EXPECT_EQ(scene.LayerConstant("backdrop", "g_Background"), expected);
}

void ExpectBackdropZoom(ScriptScene& scene, const std::vector<float>& expected)
{
    EXPECT_EQ(scene.LayerConstant("backdrop", "g_Zoom"), expected);
}
} // namespace

// A handler-only script on a shader constant of the layer's own material (Wallpaper Engine's
// IMaterial) writes the material's constants by their material names through `thisObject` at
// load with the user's saved choices; names the material does not declare still reach the layer.
TEST(ScriptMaterialObject, AHandlerOnlyScriptOnALayersOwnConstantWritesTheMaterialThroughThisObject)
{
    ScenePackage package;
    PublishScriptedMaterialScene(package);

    ScriptSceneOptions options;
    options.saved_properties = { { "custom_colors", true }, { "schemecolor", "1 0.25 0" } };
    ScriptScene scene(package, options);
    ASSERT_TRUE(scene.ok()) << scene.error();
    scene.Tick(2);
    EXPECT_TRUE(scene.ScriptErrors().empty()) << Describe(scene.ScriptErrors());
    ExpectBackdropColor(scene, { 1.0f, 0.25f, 0.0f });
    ExpectBackdropZoom(scene, { 0.75f });
    EXPECT_EQ(scene.Origin("backdrop"), (std::array<float, 3> { 64.0f, 32.0f, 0.0f }));
}

// Subsequent property edits reach the layer's own material constants through `thisObject`, and
// quiet frames preserve what the handler wrote.
TEST(ScriptMaterialObject, EditingPropertiesUpdatesALayersOwnMaterialConstantsAndHoldsAcrossQuietFrames)
{
    ScenePackage package;
    PublishScriptedMaterialScene(package);

    ScriptSceneOptions options;
    options.saved_properties = { { "custom_colors", true }, { "schemecolor", "1 0.25 0" } };
    ScriptScene scene(package, options);
    ASSERT_TRUE(scene.ok()) << scene.error();
    scene.Tick();

    // A preview document replaces the saved values, so the custom colours are held on first.
    ASSERT_TRUE(scene.SetProperty("custom_colors", true));
    ASSERT_TRUE(scene.SetProperty("schemecolor", "0 1 0.5"));
    scene.Tick();
    ExpectBackdropColor(scene, { 0.0f, 1.0f, 0.5f });

    ASSERT_TRUE(scene.SetProperty("custom_colors", false));
    scene.Tick();
    ExpectBackdropColor(scene, { 0.75f, 0.5f, 1.0f });

    ASSERT_TRUE(scene.SetProperty("depth", 0.5));
    scene.Tick(3);
    ExpectBackdropZoom(scene, { 1.0f });
    ExpectBackdropColor(scene, { 0.75f, 0.5f, 1.0f });
    EXPECT_TRUE(scene.ScriptErrors().empty()) << Describe(scene.ScriptErrors());
}

// A void `update` handler writing its own material constant keeps its write across ticks and
// hands the updated value to the next `update(value)`, and default-only uniforms resolve by
// uniform name without an authored `constantshadervalues` entry.
TEST(ScriptMaterialObject, VoidUpdateHandlerKeepsOwnConstantWriteAndResolvesDefaultOnlyUniform)
{
    ScenePackage package;
    Json         background = ScriptedValue(kVoidUpdateMaterialScript, "1 1 1");
    const auto   model      = AddScriptedMaterialModel(package, { { "background_color", background } });
    Publish(package, { PlainImage(model, 1, "backdrop") });

    ScriptScene scene(package);
    ASSERT_TRUE(scene.ok()) << scene.error();
    scene.Tick(3);
    EXPECT_TRUE(scene.ScriptErrors().empty()) << Describe(scene.ScriptErrors());
    ExpectBackdropColor(scene, { 0.25f, 0.5f, 0.75f });
    ExpectBackdropZoom(scene, { 0.85f });
}
