// Clean-room implementation from the WallpaperMachine spec e1b-scene-model.md; written without access to the original source.
#pragma once
#include <algorithm>
#include <atomic>
#include <vector>
#include <string>
#include <cstddef>
#include <string_view>
#include <span>
#include <memory>
#include <mutex>
#include "Core/MapSet.hpp"

#include "Core/Literals.hpp"
#include "Core/NoCopyMove.hpp"
#include "Type.hpp"

namespace wallpaper
{

class SceneVertexArray : NoCopy {
public:
    struct SceneVertexAttribute {
        std::string name;
        VertexType  type;
        bool        padding { true };
    };
    struct SceneVertexAttributeOffset {
        SceneVertexAttribute attr;
        usize                offset;
    };

    // `count` vertices of room, laid out as `attrs` says.
    SceneVertexArray(const std::vector<SceneVertexAttribute>& attrs, const std::size_t count,
                     bool allow_quad_records = false);
    ~SceneVertexArray();
    SceneVertexArray(SceneVertexArray&&) noexcept;
    SceneVertexArray& operator=(SceneVertexArray&&) noexcept;

    // Filling: append a whole vertex, or write one attribute / one vertex in place.
    bool AddVertex(const float*);   // one vertex of `OneSize()` words, at the end
    bool SetVertex(std::string_view name, std::span<const float> data) noexcept;
    bool SetVertexs(std::size_t index, std::span<const float> data) noexcept;

    /// The writer fills consecutive vertices from the start and returns the word count.
    /// Older vertices beyond the new draw remain available up to the high-water mark.
    template<class Writer>
    void RewritePrefix(Writer write) {
        MaterializeQuads();
        const std::span<float> storage(m_data.get(), m_capacity);
        const usize written = std::min<usize>(write(storage), storage.size());
        m_size = std::max(m_size, written);
        SetDrawnSize(written);
    }

    bool CanDeferQuadExpansion() const { return m_quads && !m_quads->raw_view.load(std::memory_order_relaxed); }

    /// One vertex-sized record supplies four vertices. The expander accepts overlapping
    /// input/output at the same address for a raw view, or a separate upload destination.
    using QuadExpander = void (*)(const float*, float*, std::size_t);
    template<class Writer>
    void RewriteQuadRecords(QuadExpander expand, Writer write) {
        // Arrays without quad storage expand immediately. Existing raw views
        // see the same data after a rewrite as after a conventional vertex write.
        if (m_quads && m_quads->expand != expand) MaterializeQuads();
        const auto capacity = m_stride ? m_capacity / m_stride / 4 : 0;
        const std::span<float> records(m_data.get(), capacity * m_stride);
        const usize quads = std::min<usize>(write(records), capacity);
        if (m_quads) {
            m_quads->expand = expand;
            m_quads->count = std::max(m_quads->count, quads);
            if (!CanDeferQuadExpansion()) MaterializeQuads();
        } else {
            expand(records.data(), records.data(), quads);
        }
        m_size = std::max(m_size, quads * 4 * m_stride);
        SetDrawnSize(quads * 4 * m_stride);
    }
    /// Copy a logical prefix, expanding repeated vertices directly at the destination.
    void CopyTo(std::span<float> destination) const noexcept;

    // Per-array flags by name.
    bool GetOption(std::string_view) const;
    void SetOption(std::string_view, bool);

    // Reading back. Sizes are counted in 4-byte words; the `...Of` forms are in bytes.
    const float* Data() const;
    usize DataSize() const { return m_size; }                                 // words filled
    usize DataSizeOf() const { return m_size * sizeof(float); }               // bytes filled
    usize VertexCount() const { return m_stride == 0 ? 0 : m_size / m_stride; }  // no divide by 0
    /// Bytes from the start an indexed draw of this array reads, when its writer said so with
    /// `SetDrawnSize` after its last write; the filled size otherwise. A per-frame mesh that is
    /// written from its first vertex every frame (particles) fills less than its high-water mark
    /// whenever fewer quads live, and its indices name only what this frame wrote.
    usize DrawnSizeOf() const { return (m_drawn_known ? m_drawn : m_size) * sizeof(float); }
    void  SetDrawnSize(usize words) noexcept {
        m_drawn       = std::min(words, m_size);
        m_drawn_known = true;
    }
    usize CapacitySize() const { return m_capacity; }                         // words allocated
    usize CapacitySizeOf() const { return m_capacity * sizeof(float); }       // bytes allocated
    usize        OneSize() const { return m_stride; }
    usize        OneSizeOf() const { return m_stride * sizeof(float); }

    const auto&                                  Attributes() const { return m_attrs; }
    // Every attribute by name with its byte offset, plus each alias at its target's offset.
    Map<std::string, SceneVertexAttributeOffset> GetAttrOffsetMap() const;
    // Lets a shader input named `alias` read attribute `target` (same bytes, no copy). An
    // alias never hides a real attribute of that name; one naming no attribute is ignored.
    void AddAlias(std::string alias, std::string target);
    const auto& Aliases() const { return m_aliases; }

    uint32_t ID() const { return m_id; }
    void     SetID(uint32_t id) { m_id = id; }

    static uint8_t TypeCount(VertexType);
    static uint8_t RealAttributeSize(const SceneVertexAttribute&);

private:
    std::vector<SceneVertexAttribute> m_attrs;
    usize                             m_stride { 0 };   // words per vertex
    usize                             m_capacity { 0 }; // words
    usize                             m_size { 0 };     // words filled
    usize                             m_drawn { 0 };    // words the draw reads, when known
    bool                              m_drawn_known { false }; // any write forgets it
    void MaterializeQuads() const noexcept;
    struct QuadRecords {
        std::mutex readers;
        QuadExpander expand { nullptr };
        usize count { 0 };
        std::atomic<bool> raw_view { false };
    };
    std::unique_ptr<QuadRecords> m_quads;
    std::unique_ptr<float[]>          m_data;
    Map<std::string, bool>            m_options;
    std::vector<std::pair<std::string, std::string>> m_aliases; // alias, target
    uint32_t                          m_id { 0 };
};
} // namespace wallpaper
