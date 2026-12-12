// Clean-room implementation from the WallpaperMachine spec e1b-scene-model.md; written without access to the original source.
#include "SceneVertexArray.h"

#include <algorithm>
#include <cstring>
#include <limits>
#include <utility>

using namespace wallpaper;

uint8_t SceneVertexArray::TypeCount(VertexType t) {
    // The enumerators run through the four float widths and then the four unsigned
    // widths, so the width is the position within its group of four, plus one.
    const int ordinal = static_cast<int>(t);
    if (ordinal < static_cast<int>(VertexType::FLOAT1) || ordinal > static_cast<int>(VertexType::UINT4))
        return 1;
    return static_cast<uint8_t>(ordinal % 4 + 1);
}

uint8_t SceneVertexArray::RealAttributeSize(const SceneVertexArray::SceneVertexAttribute& attr) {
    return attr.padding ? 4 : TypeCount(attr.type);
}

SceneVertexArray::SceneVertexArray(const std::vector<SceneVertexAttribute>& attrs,
                                   const usize count, bool allow_quad_records)
    : m_attrs(attrs) {
    if (allow_quad_records) m_quads = std::make_unique<QuadRecords>();
    for (const auto& attr : m_attrs) m_stride += RealAttributeSize(attr);
    if (m_stride == 0 || count == 0) return;
    if (count > std::numeric_limits<usize>::max() / m_stride) return; // too large to address
    const usize words = count * m_stride;
    if (words > std::numeric_limits<usize>::max() / sizeof(float)) return;
    m_capacity = words;
    m_data     = std::make_unique<float[]>(words); // value-initialised: zero
}

SceneVertexArray::~SceneVertexArray() = default;

SceneVertexArray::SceneVertexArray(SceneVertexArray&& o) noexcept
    : m_attrs(std::move(o.m_attrs)),
      m_stride(std::exchange(o.m_stride, 0)),
      m_capacity(std::exchange(o.m_capacity, 0)),
      m_size(std::exchange(o.m_size, 0)),
      m_drawn(std::exchange(o.m_drawn, 0)),
      m_drawn_known(std::exchange(o.m_drawn_known, false)),
      m_quads(std::move(o.m_quads)),
      m_data(std::move(o.m_data)),
      m_options(std::move(o.m_options)),
      m_aliases(std::move(o.m_aliases)),
      m_id(std::exchange(o.m_id, 0)) {
    o.m_attrs.clear();
    o.m_options.clear();
}

SceneVertexArray& SceneVertexArray::operator=(SceneVertexArray&& o) noexcept {
    if (this == &o) return *this;
    m_attrs    = std::move(o.m_attrs);
    m_stride   = std::exchange(o.m_stride, 0);
    m_capacity = std::exchange(o.m_capacity, 0);
    m_size     = std::exchange(o.m_size, 0);
    m_drawn       = std::exchange(o.m_drawn, 0);
    m_drawn_known = std::exchange(o.m_drawn_known, false);
    m_quads = std::move(o.m_quads);
    m_data     = std::move(o.m_data); // frees what this array held
    m_options  = std::move(o.m_options);
    m_aliases  = std::move(o.m_aliases);
    m_id       = std::exchange(o.m_id, 0);
    o.m_attrs.clear();
    o.m_options.clear();
    return *this;
}

void SceneVertexArray::MaterializeQuads() const noexcept {
    if (!m_quads || !m_quads->expand) return;
    m_quads->expand(m_data.get(), m_data.get(), m_quads->count);
    m_quads->count = 0;
    m_quads->expand = nullptr;
}

const float* SceneVertexArray::Data() const {
    // A caller may keep this pointer across subsequent writes.
    if (m_quads) {
        const std::lock_guard lock(m_quads->readers);
        m_quads->raw_view.store(true, std::memory_order_relaxed);
        MaterializeQuads();
    }
    return m_data.get();
}

void SceneVertexArray::CopyTo(std::span<float> destination) const noexcept {
    const usize bytes = std::min<usize>(destination.size_bytes(), DataSizeOf());
    if (!bytes) return;
    auto* out = destination.data();
    if (!m_quads) {
        std::memcpy(out, m_data.get(), bytes);
        return;
    }
    const std::lock_guard lock(m_quads->readers);
    if (m_quads->expand && m_quads->count) {
        const usize quad_bytes = 4 * OneSizeOf();
        const usize packed_bytes = std::min(bytes, m_quads->count * quad_bytes);
        if (packed_bytes % quad_bytes == 0) {
            m_quads->expand(m_data.get(), out, packed_bytes / quad_bytes);
            if (packed_bytes < bytes)
                std::memcpy(out + packed_bytes / sizeof(float), m_data.get() + packed_bytes / sizeof(float),
                            bytes - packed_bytes);
            return;
        }
        MaterializeQuads();
    }
    std::memcpy(out, m_data.get(), bytes);
}

bool SceneVertexArray::AddVertex(const float* data) {
    if (m_stride == 0 || m_size > m_capacity || m_capacity - m_size < m_stride) return false;
    MaterializeQuads();
    float* vertex = m_data.get() + m_size;
    std::fill(vertex, vertex + m_stride, 0.0f);
    usize next = 0;
    for (const auto& attr : m_attrs) {
        const usize components = TypeCount(attr.type);
        std::copy(data, data + components, vertex + next);
        data += components;
        next += RealAttributeSize(attr);
    }
    m_size += m_stride;
    m_drawn_known = false;
    return true;
}

bool SceneVertexArray::SetVertex(std::string_view name, std::span<const float> data) noexcept {
    // The last attribute of a name wins, as in the offset map.
    const SceneVertexAttribute* found = nullptr;
    usize                       word  = 0;
    usize                       at    = 0;
    for (const auto& attr : m_attrs) {
        if (attr.name == name) {
            found = &attr;
            word  = at;
        }
        at += RealAttributeSize(attr);
    }
    if (found == nullptr) return false;

    const usize components = TypeCount(found->type);
    const usize count      = data.size() / components;
    if (count > m_capacity / m_stride) return false;
    MaterializeQuads();
    for (usize vertex = 0; vertex < count; ++vertex) {
        std::copy_n(data.data() + vertex * components, components,
                    m_data.get() + vertex * m_stride + word);
    }
    m_size = std::max(m_size, count * m_stride);
    m_drawn_known = false;
    return true;
}

bool SceneVertexArray::SetVertexs(usize index, std::span<const float> data) noexcept {
    if (data.empty()) return true;
    usize start = 0, end = 0;
    if (__builtin_mul_overflow(index, m_stride, &start) ||
        __builtin_add_overflow(start, data.size(), &end) || end > m_capacity) {
        return false;
    }
    MaterializeQuads();
    std::copy(data.begin(), data.end(), m_data.get() + start);
    m_size = std::max(m_size, end);
    m_drawn_known = false;
    return true;
}

Map<std::string, SceneVertexArray::SceneVertexAttributeOffset>
SceneVertexArray::GetAttrOffsetMap() const {
    Map<std::string, SceneVertexAttributeOffset> map;
    usize                                        words = 0;
    for (const auto& attr : m_attrs) {
        map.insert_or_assign(attr.name, SceneVertexAttributeOffset { attr, words * sizeof(float) });
        words += RealAttributeSize(attr);
    }
    for (const auto& [alias, target] : m_aliases) {
        if (map.find(alias) != map.end()) continue;
        const auto found = map.find(target);
        if (found == map.end()) continue;
        SceneVertexAttributeOffset entry = found->second;
        entry.attr.name                  = alias;
        map.insert_or_assign(alias, entry);
    }
    return map;
}

void SceneVertexArray::AddAlias(std::string alias, std::string target) {
    m_aliases.emplace_back(std::move(alias), std::move(target));
}

bool SceneVertexArray::GetOption(std::string_view name) const {
    const auto found = m_options.find(name);
    return found != m_options.end() && found->second;
}
void SceneVertexArray::SetOption(std::string_view name, bool value) {
    m_options.insert_or_assign(std::string(name), value);
}
