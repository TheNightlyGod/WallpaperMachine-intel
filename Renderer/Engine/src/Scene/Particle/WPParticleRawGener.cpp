// Clean-room implementation from the WallpaperMachine spec e4-particle-simulation.md; written without access to the original source.
#include "WPParticleRawGener.h"

#include <algorithm>
#include <cmath>
#include <array>
#include <cstring>
#include <vector>
#include <limits>

#include "Utils/Linalg.hpp"

#include "Core/Literals.hpp"
#include "SpecTexs.hpp"
#include "ParticleModify.h"
#include "ParticleSystem.h"

#include "Utils/Logging.h"

using namespace wallpaper;
using namespace wallpaper::linalg;

namespace
{

namespace PM = ParticleModify;

/// The corner of each of a quad's four vertices in the texture: vertices 0..3.
constexpr std::array<std::array<float, 2>, 4> kCorners { { { 0.0f, 1.0f },
                                                           { 1.0f, 1.0f },
                                                           { 1.0f, 0.0f },
                                                           { 0.0f, 0.0f } } };

constexpr std::size_t kSpriteThin  = 16;
constexpr std::size_t kSpriteThick = 20;
constexpr std::size_t kRopeThin    = 24;
constexpr std::size_t kRopeThick   = 28;
constexpr std::size_t kMaxFloatsPerVertex = kRopeThick;

/// Where a mesh is written to and how much of it may be.
struct Target {
    SceneVertexArray* vertices { nullptr };
    SceneIndexArray*  indices { nullptr };
    std::size_t       floats { 0 };      // per vertex
    uint64_t          capacity { 0 };    // quads the vertices and the indices both hold
    uint64_t          quads { 0 };       // quads written so far
    uint64_t          wanted { 0 };      // quads asked for, written or not
    bool              thick { false };
    /// Vertices of the strip the geometry stage emits for one rope record; 0 for quads.
    uint32_t          strip { 0 };
};

/// Stores one quad of four vertices, `data` holding `floats` for each.
void StoreQuad(Target& t, const float* data) {
    t.vertices->SetVertexs(static_cast<std::size_t>(t.quads) * 4,
                           std::span<const float>(data, t.floats * 4));
    ++t.quads;
}

/// Stores one rope record as the `t.strip` vertices its geometry stage keeps, `data`
/// holding `floats` for each; `t.quads` counts records.
void StoreStrip(Target& t, const float* data) {
    t.vertices->SetVertexs(static_cast<std::size_t>(t.quads) * t.strip,
                           std::span<const float>(data, t.floats * t.strip));
    ++t.quads;
}

/// Extends the index data to name `records` strips of `strip` vertices, in the order D3D
/// draws a triangle strip: triangle k is (k, k+1, k+2), every odd one with its first two
/// swapped. Written once and only ever extended.
void ExtendStripIndices(SceneIndexArray& indices, uint64_t records, uint32_t strip) {
    const bool     wide        = indices.Width() == SceneIndexWidth::UInt32;
    const uint64_t per_record  = 3ull * (strip - 2);           // indices; even, as strip is
    const uint64_t slots       = wide ? per_record : per_record / 2;
    thread_local std::vector<uint32_t> wide_pattern;
    thread_local std::vector<uint16_t> half_pattern;
    for (uint64_t written = indices.DataCount() / slots; written < records; ++written) {
        const uint64_t base = written * strip;
        wide_pattern.clear();
        for (uint32_t k = 0; k + 2 < strip; ++k) {
            const uint64_t a = base + k + (k % 2), b = base + k + 1 - (k % 2), c = base + k + 2;
            wide_pattern.insert(wide_pattern.end(), { static_cast<uint32_t>(a), static_cast<uint32_t>(b),
                                                      static_cast<uint32_t>(c) });
        }
        if (wide) {
            indices.Assign(static_cast<std::size_t>(written * per_record), wide_pattern);
        } else {
            half_pattern.assign(wide_pattern.begin(), wide_pattern.end());
            indices.AssignHalf(static_cast<std::size_t>(written * per_record), half_pattern);
        }
    }
}

/// Extends the index data to name `quads` quads: vertices (0,1,3) and (1,2,3) of
/// each. Written once and only ever extended.
void ExtendIndices(SceneIndexArray& indices, uint64_t quads) {
    const bool wide = indices.Width() == SceneIndexWidth::UInt32;
    const uint64_t per_quad = wide ? 6u : 3u;
    uint64_t       written  = indices.DataCount() / per_quad;
    for (; written < quads; ++written) {
        const uint64_t base = written * 4;
        if (wide) {
            const std::array<uint32_t, 6> pattern { static_cast<uint32_t>(base),
                                                    static_cast<uint32_t>(base + 1),
                                                    static_cast<uint32_t>(base + 3),
                                                    static_cast<uint32_t>(base + 1),
                                                    static_cast<uint32_t>(base + 2),
                                                    static_cast<uint32_t>(base + 3) };
            indices.Assign(static_cast<std::size_t>(written * 6), pattern);
        } else {
            const std::array<uint16_t, 6> pattern { static_cast<uint16_t>(base),
                                                    static_cast<uint16_t>(base + 1),
                                                    static_cast<uint16_t>(base + 3),
                                                    static_cast<uint16_t>(base + 1),
                                                    static_cast<uint16_t>(base + 2),
                                                    static_cast<uint16_t>(base + 3) };
            indices.AssignHalf(static_cast<std::size_t>(written * 6), pattern);
        }
    }
}

double SmoothStep(double t) { return t * t * (3.0 - 2.0 * t); }

// --- sprites -----------------------------------------------------------------------

void WriteSprite(Target& t, const Particle& p, const Vector3d& anchor, float animation) {
    std::array<float, kMaxFloatsPerVertex * 4> quad;
    const float half = p.size / kParticleSizeOverEngine;
    for (std::size_t v = 0; v < 4; ++v) {
        float* out = quad.data() + v * t.floats;
        out[0]     = static_cast<float>(p.position.x() + anchor.x());
        out[1]     = static_cast<float>(p.position.y() + anchor.y());
        out[2]     = static_cast<float>(p.position.z() + anchor.z());
        out[3]     = 0.0f;
        out[4]     = kCorners[v][0];
        out[5]     = kCorners[v][1];
        out[6]     = p.rotation.z();
        out[7]     = half;
        out[8]     = p.color.x();
        out[9]     = p.color.y();
        out[10]    = p.color.z();
        out[11]    = p.alpha;
        std::size_t next = 12;
        if (t.thick) {
            out[12] = p.velocity.x();
            out[13] = p.velocity.y();
            out[14] = p.velocity.z();
            out[15] = animation;
            next    = 16;
        }
        out[next]     = p.rotation.x();
        out[next + 1] = p.rotation.y();
        out[next + 2] = 0.0f;
        out[next + 3] = 0.0f;
    }
    StoreQuad(t, quad.data());
}

template<bool thick>
auto PackedSpriteRecord(const Particle& p, const Vector3d& anchor, float animation) {
    constexpr std::size_t angles = thick ? 15 : 11;
    std::array<float, angles + 2> vertex {
        static_cast<float>(p.position.x() + anchor.x()),
        static_cast<float>(p.position.y() + anchor.y()),
        static_cast<float>(p.position.z() + anchor.z()),
        0.0f, 0.0f, p.rotation.z(), p.size / kParticleSizeOverEngine,
        p.color.x(), p.color.y(), p.color.z(), p.alpha,
    };
    if constexpr (thick) {
        vertex[11] = p.velocity.x();
        vertex[12] = p.velocity.y();
        vertex[13] = p.velocity.z();
        vertex[14] = animation;
    }
    vertex[angles] = p.rotation.x();
    vertex[angles + 1] = p.rotation.y();
    return vertex;
}

template<std::size_t words>
void WriteSpriteCorners(float* out, std::array<float, words> vertex) {
    for (const auto& corner : kCorners) {
        vertex[3] = corner[0];
        vertex[4] = corner[1];
        out = std::copy(vertex.begin(), vertex.end(), out);
    }
}

template<std::size_t words>
void ExpandSpriteRecords(const float* records, float* output, std::size_t count) {
    // Work backwards for an in-place readback so no unexpanded record is lost.
    const bool in_place = records == output;
    for (std::size_t step = 0; step < count; ++step) {
        const auto index = in_place ? count - step - 1 : step;
        std::array<float, words> vertex;
        std::copy_n(records + index * words, words, vertex.begin());
        WriteSpriteCorners(output + index * words * 4, vertex);
    }
}

template<typename Write>
void GenerateSprites(std::span<const std::unique_ptr<ParticleInstance>> instances, Target& t,
                     ParticleRawGenSpecOp& spec, const ParticleRenderScale& scale, Write write) {
    for (const auto& instance : instances) {
        if (! instance || instance->IsNoLiveParticle()) continue;
        const auto& bound  = instance->GetBoundedData();
        const Vector3d anchor = scale.positions_include_binding ? Vector3d::Zero() : bound.pos.cast<double>();
        for (const auto& p : instance->Particles()) {
            if (! PM::LifetimeOk(p)) continue;
            ++t.wanted;
            if (t.quads >= t.capacity) continue;
            float animation = p.lifetime;
            if (spec) spec(p, ParticleRawGenSpec { &animation });
            write(p, anchor, animation);
        }
    }
}

template<bool thick>
void GeneratePackedSprites(std::span<const std::unique_ptr<ParticleInstance>> instances,
                           Target& target, ParticleRawGenSpecOp& spec, const ParticleRenderScale& scale) {
    constexpr std::size_t words_per_quad = 4 * ((thick ? kSpriteThick : kSpriteThin) - 3);
    if (target.vertices->CanDeferQuadExpansion()) {
        constexpr std::size_t words = words_per_quad / 4;
        target.vertices->RewriteQuadRecords(ExpandSpriteRecords<words>, [&](std::span<float> storage) {
            GenerateSprites(instances, target, spec, scale,
                            [&](const Particle& p, const Vector3d& anchor, float animation) {
                                const auto record = PackedSpriteRecord<thick>(p, anchor, animation);
                                std::copy(record.begin(), record.end(), storage.data() + target.quads * words);
                                ++target.quads;
                            });
            return target.quads;
        });
        return;
    }
    target.vertices->RewritePrefix([&](std::span<float> storage) {
        GenerateSprites(instances, target, spec, scale,
                        [&](const Particle& p, const Vector3d& anchor, float animation) {
                            WriteSpriteCorners(storage.data() + target.quads * words_per_quad,
                                               PackedSpriteRecord<thick>(p, anchor, animation));
                            ++target.quads;
                        });
        return target.quads * words_per_quad;
    });
}

// --- ropes -------------------------------------------------------------------------

/// A station on a ribbon: where it lies and how the ribbon looks there.
struct Station {
    Vector3d at;
    Vector3d tint;
    double   opacity;
    double   radius;
};

Station StationOf(const Particle& p, const Vector3d& anchor) {
    return { Vector3d { p.position.x() + anchor.x(), p.position.y() + anchor.y(),
                        p.position.z() + anchor.z() },
             Vector3d { p.color.x(), p.color.y(), p.color.z() }, p.alpha,
             static_cast<double>(p.size) / kParticleSizeOverEngine };
}

/// The station a fraction `s` of the way from `a` to `b`.
Station Between(const Station& a, const Station& b, double s) {
    return { Vector3d(a.at + (b.at - a.at) * s), Vector3d(a.tint + (b.tint - a.tint) * s),
             a.opacity + (b.opacity - a.opacity) * s, a.radius + (b.radius - a.radius) * s };
}

struct StripParams {
    uint32_t pieces { 1 };     // pieces drawn between two connected stations
    float    uv_scale { 1.0f };
    float    length { 0.0f };  // WE's record length for one piece per pair (points / uvscale)
    double   along_offset { 0.0 }; // added to every piece's position along the strip
};

/// Everything the vertex data of one ribbon piece is made of.
struct PieceData {
    Station  head;            // where the piece starts
    Station  tail;            // where it ends
    Vector3d handle_head;     // first control vector
    Vector3d handle_tail;     // second control vector
    float    encoded_length;  // the strip's encoded length
    float    along;           // the piece's position along the strip
};

/// Fills a vertex front to back in groups of four floats.
class GroupWriter {
public:
    explicit GroupWriter(float* first) : m_next(first) {}

    void Group(float a, float b, float c, float d) {
        m_next[0] = a;
        m_next[1] = b;
        m_next[2] = c;
        m_next[3] = d;
        m_next += 4;
    }
    void Group(const Vector3d& xyz, double w) {
        Group(static_cast<float>(xyz.x()), static_cast<float>(xyz.y()), static_cast<float>(xyz.z()),
              static_cast<float>(w));
    }

private:
    float* m_next;
};

/// How far along its record strip vertex `k` of `strip` lies: the start pair, the
/// subdivision points at smoothstep spacing, the end pair (genericropeparticle.geom).
double StripFraction(uint32_t k, uint32_t strip) {
    if (k < 2) return 0.0;
    if (k + 2 >= strip) return 1.0;
    const double points = (strip - 4) / 2 + 1;
    return SmoothStep(static_cast<double>((k - 2) / 2 + 1) / points);
}

template<bool endpoint_fades>
void WritePiece(Target& t, const PieceData& piece) {
    // The largest strip: 4 + 2 * 32 subdivision vertices.
    constexpr std::size_t kMaxStrip = 68;
    std::array<float, kMaxFloatsPerVertex * kMaxStrip> record;
    const uint32_t vertices = t.strip != 0 ? t.strip : static_cast<uint32_t>(kCorners.size());
    for (uint32_t corner = 0; corner < vertices; ++corner) {
        GroupWriter vertex(record.data() + corner * t.floats);
        double radius = piece.head.radius, opacity = piece.head.opacity;
        if constexpr (endpoint_fades) {
            // Thin native records have one size and colour. The GS expands them
            // to the two faded endpoints; each vertex here carries the value of
            // the place it draws: its quad corner, or the strip vertex it keeps.
            if (!t.thick) {
                const double at = t.strip != 0 ? StripFraction(corner, t.strip) : kCorners[corner][1];
                radius += (piece.tail.radius - radius) * at;
                opacity += (piece.tail.opacity - opacity) * at;
            }
        }
        vertex.Group(piece.head.at, radius);
        vertex.Group(piece.tail.at, piece.encoded_length);
        vertex.Group(piece.handle_head, piece.along);
        vertex.Group(piece.handle_tail, piece.tail.radius);
        if (t.thick) vertex.Group(piece.tail.tint, piece.tail.opacity);
        if (t.strip != 0) vertex.Group(static_cast<float>(corner), 0.0f, 0.0f, 0.0f);
        else vertex.Group(kCorners[corner][0], kCorners[corner][1], 0.0f, 0.0f);
        vertex.Group(piece.head.tint, opacity);
    }
    if (t.strip != 0) StoreStrip(t, record.data());
    else StoreQuad(t, record.data());
}

/// The heading of a strip at station `i`: the difference of the stations on
/// either side, an end station using itself for the side it lacks.
Vector3d HeadingAt(const Station* stations, std::size_t count, std::size_t i) {
    const std::size_t before = i > 0 ? i - 1 : i;
    const std::size_t after  = std::min(i + 1, count - 1);
    return stations[after].at - stations[before].at;
}

/// Writes the pieces of one strip: each pair of consecutive stations becomes
/// `pieces` pieces along a smooth curve through them, spaced by smoothstep.
template<bool endpoint_fades = false>
void WriteStrip(Target& t, const Station* stations, std::size_t count, const StripParams& params) {
    if (count < 2) return;
    const uint32_t pieces    = std::max<uint32_t>(params.pieces, 1);
    const double   total     = static_cast<double>(count - 1) * pieces;
    // Pieces subdivide each pair, so the length counts pairs and adds no repeats.
    const float    encoded   = (params.length - 1.0f) * static_cast<float>(pieces) + 1.0f;

    for (std::size_t i = 0; i + 1 < count; ++i) {
        const Station& first = stations[i];
        const Station& last  = stations[i + 1];
        const Vector3d chord = last.at - first.at;
        // No piece between coincident stations; the strip's counting goes on.
        if (chord.norm() < 1.0e-6) continue;

        Vector3d lead  = HeadingAt(stations, count, i);
        Vector3d trail = HeadingAt(stations, count, i + 1);
        if (lead.norm() < 1.0e-12) lead = chord;
        if (trail.norm() < 1.0e-12) trail = chord;
        const Vector3d inner_first = first.at + lead * 0.15;
        const Vector3d inner_last  = last.at - trail * 0.15;

        const auto point_at = [&](double s) -> Vector3d {
            const double u = 1.0 - s;
            return first.at * (u * u * u) + inner_first * (3.0 * u * u * s) +
                   inner_last * (3.0 * u * s * s) + last.at * (s * s * s);
        };
        const auto slope_at = [&](double s) -> Vector3d {
            const double u = 1.0 - s;
            return (inner_first - first.at) * (3.0 * u * u) + (inner_last - inner_first) * (6.0 * u * s) +
                   (last.at - inner_last) * (3.0 * s * s);
        };

        for (uint32_t j = 0; j < pieces; ++j) {
            ++t.wanted;
            if (t.quads >= t.capacity) continue;
            const bool   at_first = j == 0;
            const bool   at_last  = j + 1 == pieces;
            const double s0 = at_first ? 0.0 : SmoothStep(static_cast<double>(j) / pieces);
            const double s1 = at_last ? 1.0 : SmoothStep(static_cast<double>(j + 1) / pieces);

            PieceData piece;
            piece.head = Between(first, last, s0);
            piece.tail = Between(first, last, s1);
            if (at_first) piece.head.at = first.at; else piece.head.at = point_at(s0);
            if (at_last) piece.tail.at = last.at; else piece.tail.at = point_at(s1);
            // The piece's own tangents, scaled so the shader's curve through its
            // two ends is the stretch of the pair's curve between s0 and s1.
            const double span = (s1 - s0) / 0.45;
            piece.handle_head = piece.tail.at - slope_at(s0) * span;
            piece.handle_tail = piece.head.at + slope_at(s1) * span;
            const double index = static_cast<double>(i) * pieces + j;
            piece.along        = static_cast<float>(index + params.along_offset);
            piece.encoded_length = encoded;
            WritePiece<endpoint_fades>(t, piece);
        }
    }
}

void GenerateRopes(std::span<const std::unique_ptr<ParticleInstance>> instances, Target& t,
                   const ParticleRenderScale& scale) {
    thread_local std::vector<Station> strip;
    StripParams params;
    // The geometry stage subdivides each pair itself; WE writes one record per pair.
    params.pieces    = t.strip != 0 ? 1u : std::clamp<uint32_t>(scale.rope_subdivision, 1u, 64u);
    params.uv_scale  = RopeUvScaleOrOne(scale.uv_scale);

    for (const auto& instance : instances) {
        if (! instance || instance->IsNoLiveParticle()) continue;
        const auto&    bound = instance->GetBoundedData();
        const Vector3d anchor = scale.positions_include_binding ? Vector3d::Zero() : bound.pos.cast<double>();
        strip.clear();
        for (const auto& p : instance->Particles()) {
            if (PM::LifetimeOk(p)) strip.push_back(StationOf(p, anchor));
        }
        if (strip.size() < 2) continue;
        params.length         = EncodeRopeTrailLength(static_cast<float>(strip.size()), params.uv_scale);
        params.along_offset   = 0.0;
        // The steady count is rate x lifetime with the rate bounded by the frame-rate cap
        // while the rope holds fewer (0x1402309B5), as for scrolling.
        double steady_rate = scale.rope_rate;
        if (steady_rate * scale.rope_lifetime > static_cast<double>(strip.size()) && scale.target_fps > 0)
            steady_rate = std::min<double>(scale.target_fps, steady_rate);
        const double steady = steady_rate * scale.rope_lifetime;
        if (scale.uv_smoothing && ! scale.uv_scrolling && steady > 0.0 &&
            static_cast<double>(strip.size()) >= steady - 1.0) {
            // A rope that holds its steady count is measured against it less one and starts
            // at its first particle's age over the spacing of births, saturated, less one,
            // so the texture slides smoothly as the oldest particle ages out
            // (0x140230A42-0x140230A7C).
            // Measured against the steady count less one, so the smoothed rope spans
            // n / (steady - 1) repeats (probe rope-uv-v5: 1.1 against the plain 1.0), and
            // started by WE's +600 of the strip's first entry, the newest particle's age,
            // over one birth spacing: the texture slides one point between births.
            const double spacing = 1.0 / steady_rate;
            params.length        = EncodeRopeTrailLength(static_cast<float>(steady - 1.0), params.uv_scale);
            double newest = std::numeric_limits<double>::infinity();
            for (const auto& p : instance->Particles())
                if (PM::LifetimeOk(p)) newest = std::min(newest, PM::LifetimePassed(p));
            params.along_offset  = (std::clamp(newest / spacing, 0.0, 1.0) - 1.0) * params.pieces;
        }
        if (scale.uv_scrolling) {
            // WE measures a scrolling rope against what it holds once steady, rate x
            // lifetime less one, the rate bounded by the frame-rate cap while it holds
            // fewer, and moves it on by one for each particle that has died
            // (0x1402308A0, probe rope-uv-v4). `uvsmoothing` draws as without until
            // the rope is steady (probe rope-uv-v3).
            double rate = scale.rope_rate;
            if (rate * scale.rope_lifetime > static_cast<double>(strip.size()) && scale.target_fps > 0)
                rate = std::min<double>(scale.target_fps, rate);
            params.length       = EncodeRopeTrailLength(static_cast<float>(rate * scale.rope_lifetime - 1.0),
                                                        params.uv_scale);
            params.along_offset = static_cast<double>(instance->Deaths()) * params.pieces;
        }
        WriteStrip(t, strip.data(), strip.size(), params);
    }
}

void GenerateRopeTrails(std::span<const std::unique_ptr<ParticleInstance>> instances, Target& t,
                        const ParticleRenderScale& scale) {
    thread_local std::vector<Station> strip;
    StripParams params;
    params.pieces    = t.strip != 0 ? 1u : std::clamp<uint32_t>(scale.rope_subdivision, 1u, 64u);
    params.uv_scale  = RopeUvScaleOrOne(scale.uv_scale);
    const double fraction = std::clamp(static_cast<double>(scale.trail_fraction), 0.0, 1.0);
    const uint8_t fades = scale.uv_scrolling ? scale.trail_fade_flags : 0;

    for (const auto& instance : instances) {
        if (! instance || instance->IsNoLiveParticle()) continue;
        const auto&    bound  = instance->GetBoundedData();
        const Vector3d anchor = scale.positions_include_binding ? Vector3d::Zero() : bound.pos.cast<double>();
        const auto     particles = instance->Particles();
        const auto     trails    = instance->Trails();
        for (std::size_t slot = 0; slot < particles.size() && slot < trails.size(); ++slot) {
            const Particle& p = particles[slot];
            if (! PM::LifetimeOk(p)) continue;
            const ParticleTrailHistory& history = trails[slot];
            const uint32_t              held    = history.Count();
            if (held == 0) continue;

            // The particle as drawn now, then its recorded points newest to oldest.
            strip.clear();
            const Station appearance = StationOf(p, anchor);
            const auto fade = [&](Station& station, uint32_t index) {
                if (fades == 0) return;
                const float phase = static_cast<float>(std::clamp(
                    (static_cast<double>(index) - (1.0 - fraction)) / history.Capacity(), 0.0, 1.0));
                const float weight = std::sin(phase * 3.141f);
                if ((fades & 1u) != 0) station.opacity *= weight;
                if ((fades & 2u) != 0) station.radius *= weight;
            };
            Station head = appearance;
            fade(head, 0);
            strip.push_back(head);
            for (uint32_t age = 0; age < held; ++age) {
                Station recorded = appearance;
                const auto& where = history.At(age).position;
                recorded.at       = Vector3d { where.x(), where.y(), where.z() };
                fade(recorded, age + 1);
                strip.push_back(recorded);
            }
            // The oldest point stays where it was recorded (0x1402308A0); the
            // period fraction moves only the texture coordinate.

            // WE writes the held count times 1 / uvscale (0x1402308A0). A scrolling
            // trail here is measured against its whole history, which pieces subdivide.
            const double pieces   = params.pieces;
            const double capacity = static_cast<double>(history.Capacity());
            if (scale.uv_scrolling) {
                const double units = pieces != 1.0 ? capacity * pieces : capacity;
                params.length = static_cast<float>(((units - 1.0) / params.uv_scale + 1.0 - 1.0) / pieces + 1.0);
            } else {
                params.length = EncodeRopeTrailLength(static_cast<float>(held), params.uv_scale);
            }
            if (fades != 0) WriteStrip<true>(t, strip.data(), strip.size(), params);
            else WriteStrip(t, strip.data(), strip.size(), params);
        }
    }
}

} // namespace

namespace {

void GenerateParticlePrimitives(std::span<const std::unique_ptr<ParticleInstance>> instances,
                                Target& target, ParticleRawGenSpecOp& specOp,
                                ParticleRenderScale render_scale, bool rope_trail, bool rope,
                                bool packed, bool thick) {
    if (rope_trail) {
        GenerateRopeTrails(instances, target, render_scale);
        return;
    }
    if (rope) {
        GenerateRopes(instances, target, render_scale);
        return;
    }
    if (packed) {
        if (thick) GeneratePackedSprites<true>(instances, target, specOp, render_scale);
        else GeneratePackedSprites<false>(instances, target, specOp, render_scale);
        return;
    }
    GenerateSprites(instances, target, specOp, render_scale,
                    [&](const Particle& p, const Vector3d& anchor, float animation) {
                        WriteSprite(target, p, anchor, animation);
                    });
}

void UpdateParticleOverflow(bool rope, const Target& target, ParticleOverflowFlags& overflow_flags) {
    // What did not fit is dropped and said once; the latch clears when the
    // count fits again.
    if (target.wanted > target.capacity) {
        if (rope) {
            if (! overflow_flags.rope_capacity) {
                overflow_flags.rope_capacity = true;
                LOG_ERROR("rope needs %llu pieces but its mesh holds %llu; the rest are not drawn",
                          static_cast<unsigned long long>(target.wanted),
                          static_cast<unsigned long long>(target.capacity));
            }
            return;
        }
        if (! overflow_flags.index) {
            overflow_flags.index = true;
            LOG_ERROR("particles need %llu quads but the mesh holds %llu; the rest are not drawn",
                      static_cast<unsigned long long>(target.wanted),
                      static_cast<unsigned long long>(target.capacity));
        }
        return;
    }
    if (rope && target.wanted < target.capacity) overflow_flags.rope_capacity = false;
    if (! rope) overflow_flags.index = false;
}

} // namespace

void WPParticleRawGener::GenGLData(std::span<const std::unique_ptr<ParticleInstance>> instances,
                                   SceneMesh& mesh, ParticleRawGenSpecOp& specOp,
                                   ParticleRenderScale render_scale,
                                   ParticleOverflowFlags& overflow_flags) {
    if (mesh.VertexCount() == 0 || mesh.IndexCount() == 0) return;
    auto& vertices = mesh.GetVertexArray(0);
    auto& indices  = mesh.GetIndexArray(0);

    const bool rope_trail = vertices.GetOption(WE_PRENDER_ROPETRAIL);
    const bool rope       = rope_trail || vertices.GetOption(WE_PRENDER_ROPE);
    const bool thick      = vertices.GetOption(WE_CB_THICK_FORMAT);
    const bool packed     = !rope && !vertices.Attributes().empty() && !vertices.Attributes()[0].padding;
    const std::size_t expected = rope ? (thick ? kRopeThick : kRopeThin)
                                      : (thick ? kSpriteThick : kSpriteThin) - (packed ? 3 : 0);
    if (vertices.OneSize() != expected) {
        LOG_ERROR("particle mesh has %zu floats per vertex where its renderer writes %zu; nothing "
                  "is drawn",
                  static_cast<std::size_t>(vertices.OneSize()), expected);
        indices.SetDrawIndexCount(0);
        return;
    }

    Target target;
    target.vertices = &vertices;
    target.indices  = &indices;
    target.floats   = expected;
    target.thick    = thick;
    if (rope && vertices.GetOption(WE_PRENDER_GEOMETRY)) {
        // A pair's strip: two vertices at each end and two at each subdivision point.
        target.strip = 2u + 2u * std::clamp<uint32_t>(render_scale.rope_subdivision, 1u, 33u);
    }
    target.capacity = std::min<uint64_t>(indices.QuadCapacity(), vertices.CapacitySize() / (expected * 4));
    if (target.strip != 0) {
        // A strip of 4 + 2s vertices and 2 + 2s triangles fits the s + 1 quads sized for it.
        const uint64_t quads_per_record = (target.strip - 2) / 2;
        target.capacity = std::min<uint64_t>(indices.QuadCapacity() / quads_per_record,
                                             vertices.CapacitySize() / (expected * target.strip));
    }

    GenerateParticlePrimitives(instances, target, specOp, render_scale, rope_trail, rope, packed, thick);
    UpdateParticleOverflow(rope, target, overflow_flags);

    uint64_t draw = 0;
    const uint64_t per_unit = target.strip != 0 ? 3ull * (target.strip - 2) : 6ull;
    if (! CheckedMulU64(target.quads, per_unit, draw)) {
        indices.SetDrawIndexCount(0);
        return;
    }
    if (target.strip != 0) ExtendStripIndices(indices, target.quads, target.strip);
    else ExtendIndices(indices, target.quads);
    indices.SetDrawIndexCount(static_cast<std::size_t>(draw));
    // The indices drawn name only the vertices written above, from the first one on; what
    // lies past them is an earlier frame's and no draw reads it.
    const uint64_t per_record = target.strip != 0 ? target.strip : 4u;
    vertices.SetDrawnSize(static_cast<std::size_t>(target.quads * per_record * target.floats));
}
