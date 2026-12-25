//
//  OAGCompareValues.cpp
//  OpenAttributeGraphCxx

#include <OpenAttributeGraph/OAGComparison.h>
#include <OpenAttributeGraphCxx/Comparison/OAGComparisonPrivate.h>
#include <OpenAttributeGraphCxx/Runtime/metadata.hpp>

#include <swift/Runtime/Casting.h>
#include <algorithm>
#include <cstring>
#include <mutex>
#include <shared_mutex>
#include <unordered_map>

using OAG::swift::field;
using OAG::swift::metadata;

// Swift 6.2 added isolated conformances. An older runtime lacks these functions, so they must not be required.
namespace swift {
extern "C" __attribute__((weak)) size_t swift_ConformanceExecutionContextSize;
extern "C" __attribute__((weak)) const WitnessTable *swift_conformsToProtocolWithExecutionContext(
    const Metadata *type, const ProtocolDescriptor *protocol, ConformanceExecutionContext *context);
extern "C" __attribute__((weak)) bool swift_isInConformanceExecutionContext(
    const Metadata *type, const ConformanceExecutionContext *context);
}

#define OAG_STRINGIFY_(x) #x
#define OAG_STRINGIFY(x) OAG_STRINGIFY_(x)
extern "C" const char equatable_descriptor __asm__(OAG_STRINGIFY(__USER_LABEL_PREFIX__) "$sSQMp");

namespace {

/// How to compare two values of one type in one mode.
struct Layout {
    enum class Kind { Bytes, Equatable, Fields, Enum, Existential, ClassExistential };

    struct Item {
        size_t offset;
        size_t size;
        const Layout *layout; // nullptr: compare the bytes
    };

    Kind kind = Kind::Bytes;
    const metadata *type;
    OAGComparisonMode mode;
    const WitnessTable *equatable = nullptr;
    std::vector<uintptr_t> isolation;     // Equatable: the execution context of an isolated conformance
    std::vector<Item> items;              // Fields
    std::vector<field> cases;             // Enum: the payload cases
    std::vector<const Layout *> payloads; // Enum: nullptr for indirect and unresolved payloads
};

const Layout *layout_for(const metadata *type, OAGComparisonMode mode);

bool compare(const Layout &layout, const unsigned char *lhs, const unsigned char *rhs);

const unsigned char *box_value(const unsigned char *reference, const metadata *type) {
    size_t mask = type->getValueWitnesses()->getAlignmentMask();
    return *reinterpret_cast<const unsigned char *const *>(reference) + ((sizeof(HeapObject) + mask) & ~mask);
}

/// A copy of a multi-payload enum, projected to its payload so that the original is not modified.
class Payload {
    const field &_case;
    alignas(16) unsigned char _inline[64];
    size_t _alignment;
    void *_buffer;

public:
    Payload(const metadata *type, const field &enum_case, const unsigned char *value) : _case(enum_case) {
        size_t size = type->vw_size();
        _alignment = std::max<size_t>(type->getValueWitnesses()->getAlignmentMask() + 1, 16);
        _buffer = size <= sizeof(_inline) && _alignment == 16
            ? _inline
            : ::operator new(size, std::align_val_t(_alignment));
        auto copy = static_cast<OpaqueValue *>(_buffer);
        type->vw_initializeWithCopy(copy, reinterpret_cast<OpaqueValue *>(const_cast<unsigned char *>(value)));
        type->vw_destructiveProjectEnumData(copy);
    }

    ~Payload() {
        if (_case.indirect) {
            swift_release(*static_cast<HeapObject **>(_buffer));
        } else {
            _case.type->vw_destroy(static_cast<OpaqueValue *>(_buffer));
        }
        if (_buffer != _inline) {
            ::operator delete(_buffer, std::align_val_t(_alignment));
        }
    }

    Payload(const Payload &) = delete;

    const unsigned char *data() const { return static_cast<const unsigned char *>(_buffer); }
};

bool compare_payload(const Layout &layout, size_t tag, const unsigned char *lhs, const unsigned char *rhs) {
    const field &enum_case = layout.cases[tag];
    if (!enum_case.indirect) {
        return compare(*layout.payloads[tag], lhs, rhs);
    }
    if (layout.mode == OAGComparisonModeBitwise) {
        return std::memcmp(lhs, rhs, sizeof(void *)) == 0;
    }
    return compare(*layout_for(enum_case.type, layout.mode),
                   box_value(lhs, enum_case.type), box_value(rhs, enum_case.type));
}

bool compare(const Layout &layout, const unsigned char *lhs, const unsigned char *rhs) {
    const metadata *type = layout.type;
    switch (layout.kind) {
    case Layout::Kind::Bytes:
        return std::memcmp(lhs, rhs, type->vw_size()) == 0;
    case Layout::Kind::Equatable: {
        if (!layout.isolation.empty() &&
            !swift_isInConformanceExecutionContext(
                type, reinterpret_cast<const ConformanceExecutionContext *>(layout.isolation.data()))) {
            return std::memcmp(lhs, rhs, type->vw_size()) == 0;
        }
        // The `==` requirement follows the conformance descriptor in the witness table.
        typedef uint8_t (*Equals)(const void *, const void *, OAG_SWIFT_CONTEXT const Metadata *, const Metadata *,
                                  const WitnessTable *) OAG_SWIFT_CC(swift);
        auto equals = reinterpret_cast<const Equals *>(layout.equatable)[1];
        return equals(lhs, rhs, type, type, layout.equatable) & 1;
    }
    case Layout::Kind::Fields:
        for (auto &item : layout.items) {
            const unsigned char *a = lhs + item.offset, *b = rhs + item.offset;
            if (item.layout ? !compare(*item.layout, a, b) : std::memcmp(a, b, item.size) != 0) {
                return false;
            }
        }
        return true;
    case Layout::Kind::Enum: {
        auto a = reinterpret_cast<const OpaqueValue *>(lhs);
        auto b = reinterpret_cast<const OpaqueValue *>(rhs);
        size_t tag = type->vw_getEnumTag(a);
        if (tag != type->vw_getEnumTag(b)) {
            return false;
        }
        if (tag >= layout.cases.size()) {
            return true;
        }
        const field &enum_case = layout.cases[tag];
        if (enum_case.type == nullptr) {
            return std::memcmp(lhs, rhs, type->vw_size()) == 0;
        }
        // A single payload is stored as it is.
        if (layout.cases.size() == 1) {
            return compare_payload(layout, tag, lhs, rhs);
        }
        Payload left(type, enum_case, lhs), right(type, enum_case, rhs);
        return compare_payload(layout, tag, left.data(), right.data());
    }
    case Layout::Kind::Existential: {
        // Three words of storage, then the dynamic type.
        auto dynamic_type = reinterpret_cast<const metadata *const *>(lhs)[3];
        if (dynamic_type != reinterpret_cast<const metadata *const *>(rhs)[3]) {
            return false;
        }
        if (!dynamic_type->getValueWitnesses()->isValueInline()) {
            lhs = box_value(lhs, dynamic_type);
            rhs = box_value(rhs, dynamic_type);
        }
        return compare(*layout_for(dynamic_type, layout.mode), lhs, rhs);
    }
    case Layout::Kind::ClassExistential: {
        auto object_type = [](const unsigned char *reference) {
            return swift_getObjectType(*reinterpret_cast<HeapObject *const *>(reference));
        };
        auto dynamic_type = object_type(lhs);
        if (dynamic_type != object_type(rhs)) {
            return false;
        }
        return compare(*layout_for(static_cast<const metadata *>(dynamic_type), layout.mode), lhs, rhs);
    }
    }
}

// Their `==` compares bytes, and skipping it lets adjacent integer fields merge into one memcmp.
bool is_integer(const metadata *type) {
    static const auto integers = [] {
        std::vector<const Metadata *> types;
        for (const char *name : {"Sb", "Si", "Su", "s4Int8V", "s5Int16V", "s5Int32V", "s5Int64V",
                                 "s5UInt8V", "s6UInt16V", "s6UInt32V", "s6UInt64V"}) {
            types.push_back(swift_getTypeByMangledNameInContext(name, std::strlen(name), nullptr, nullptr));
        }
        return types;
    }();
    return std::find(integers.begin(), integers.end(), type) != integers.end();
}

void build_fields(Layout &layout, const std::vector<field> &fields) {
    for (auto &member : fields) {
        size_t size = member.type->vw_size();
        const Layout *child = member.strong ? layout_for(member.type, layout.mode) : nullptr;
        if (child != nullptr && child->kind == Layout::Kind::Bytes) {
            child = nullptr;
        }
        auto &items = layout.items;
        if (child == nullptr && !items.empty() && items.back().layout == nullptr &&
            items.back().offset + items.back().size == member.offset) {
            items.back().size += size;
        } else if (child != nullptr || size != 0) {
            items.push_back({member.offset, size, child});
        }
    }
    bool plain = layout.items.size() == 1 && layout.items[0].layout == nullptr &&
        layout.items[0].size == layout.type->vw_size();
    layout.kind = plain ? Layout::Kind::Bytes : Layout::Kind::Fields;
}

bool find_equatable(Layout &layout) {
    if (&swift_conformsToProtocolWithExecutionContext == nullptr) {
        layout.equatable = swift_conformsToProtocol(layout.type, &equatable_descriptor);
        return layout.equatable != nullptr;
    }
    std::vector<uintptr_t> context((swift_ConformanceExecutionContextSize + sizeof(uintptr_t) - 1) / sizeof(uintptr_t));
    layout.equatable = swift_conformsToProtocolWithExecutionContext(
        layout.type, reinterpret_cast<const ProtocolDescriptor *>(&equatable_descriptor),
        reinterpret_cast<ConformanceExecutionContext *>(context.data()));
    // The context of a nonisolated conformance stays zero.
    if (std::any_of(context.begin(), context.end(), [](uintptr_t word) { return word != 0; })) {
        layout.isolation = std::move(context);
    }
    return layout.equatable != nullptr;
}

void build(Layout &layout) {
    const metadata *type = layout.type;
    auto mode = layout.mode;
    // Reflection records a noncopyable field as (), and an enum payload cannot be copied to be projected.
    if (!type->is_copyable()) {
        return;
    }
    if (mode == OAGComparisonModeEquatableAlways ||
        (mode == OAGComparisonModeEquatableUnlessPOD && !type->getValueWitnesses()->isPOD())) {
        if (!is_integer(type) && find_equatable(layout)) {
            layout.kind = Layout::Kind::Equatable;
            return;
        }
    }

    std::vector<field> fields;
    switch (type->getKind()) {
    case MetadataKind::Struct:
    case MetadataKind::Tuple:
        if (type->read_fields(fields)) {
            build_fields(layout, fields);
        }
        break;
    case MetadataKind::Enum:
    case MetadataKind::Optional:
        if (!type->getValueWitnesses()->flags.hasEnumWitnesses() || !type->read_fields(fields) || fields.empty()) {
            break;
        }
        layout.kind = Layout::Kind::Enum;
        for (auto &enum_case : fields) {
            layout.payloads.push_back(enum_case.type == nullptr || enum_case.indirect
                                          ? nullptr
                                          : layout_for(enum_case.type, mode));
        }
        layout.cases = std::move(fields);
        break;
    case MetadataKind::Existential: {
        auto existential = static_cast<const ExistentialTypeMetadata *>(static_cast<const Metadata *>(type));
        // An error existential is one reference to a box: compared by identity.
        if (existential->Flags.getSpecialProtocol() != SpecialProtocol::Error) {
            layout.kind = existential->isClassBounded() ? Layout::Kind::ClassExistential : Layout::Kind::Existential;
        }
        break;
    }
    default:
        // Classes, functions, metatypes and builtins.
        break;
    }
}

struct LayoutCache {
    std::shared_mutex mutex;
    // The key is the type metadata, which is pointer aligned, plus the mode in the low bits.
    std::unordered_map<uintptr_t, const Layout *> layouts;
    std::unordered_map<const void *, OAGComparisonMode> overrides;
    uint64_t generation = 0;

    static LayoutCache &shared() {
        static LayoutCache *cache = new LayoutCache();
        return *cache;
    }
};

const Layout *layout_for(const metadata *type, OAGComparisonMode mode) {
    LayoutCache &cache = LayoutCache::shared();
    uintptr_t key = reinterpret_cast<uintptr_t>(type) | mode;
    while (true) {
        uint64_t generation;
        auto effective_mode = mode;
        {
            std::shared_lock lock(cache.mutex);
            if (auto found = cache.layouts.find(key); found != cache.layouts.end()) {
                return found->second;
            }
            generation = cache.generation;
            if (auto descriptor = type->descriptor()) {
                if (auto found = cache.overrides.find(descriptor); found != cache.overrides.end()) {
                    effective_mode = found->second;
                }
            }
        }
        auto layout = new Layout();
        layout->type = type;
        layout->mode = effective_mode;
        // Built unlocked: it recurses and calls into the runtime.
        build(*layout);
        std::unique_lock lock(cache.mutex);
        if (generation == cache.generation) {
            auto [entry, inserted] = cache.layouts.try_emplace(key, layout);
            if (!inserted) {
                delete layout;
            }
            return entry->second;
        }
        delete layout;
    }
}

// Modes above the last one mean the last one.
OAGComparisonMode clamped_mode(uint32_t mode) {
    return OAGComparisonMode(std::min<uint32_t>(mode, OAGComparisonModeEquatableAlways));
}

const Layout *layout_for(OAGTypeID type_id, OAGComparisonOptions options) {
    return layout_for(reinterpret_cast<const metadata *>(type_id),
                      clamped_mode(options & OAGComparisonOptionsComparisonModeMask));
}

} // namespace

const void *OAGComparisonStateGetDestination(OAGComparisonState state) {
    return ((const OAGComparisonStateStorage *)state)->destination;
}

const void *OAGComparisonStateGetSource(OAGComparisonState state) {
    return ((const OAGComparisonStateStorage *)state)->source;
}

OAGFieldRange OAGComparisonStateGetFieldRange(OAGComparisonState state) {
    return ((const OAGComparisonStateStorage *)state)->field_range;
}

OAGTypeID OAGComparisonStateGetFieldType(OAGComparisonState state) {
    return ((const OAGComparisonStateStorage *)state)->field_type;
}

bool OAGCompareValues(const void *lhs, const void *rhs, OAGTypeID type, OAGComparisonOptions options) {
    return compare(*layout_for(type, options),
                   static_cast<const unsigned char *>(lhs), static_cast<const unsigned char *>(rhs));
}

const unsigned char *_Nullable OAGPrefetchCompareValues(OAGTypeID type_id,
                                                       OAGComparisonOptions options,
                                                       uint32_t priority) {
    // Opaque to callers: the cached layout, built now.
    return reinterpret_cast<const unsigned char *>(layout_for(type_id, options));
}

void OAGOverrideComparisonForTypeDescriptor(void *descriptor, OAGComparisonMode mode) {
    LayoutCache &cache = LayoutCache::shared();
    std::unique_lock lock(cache.mutex);
    cache.overrides[descriptor] = clamped_mode(mode);
    // Old layouts may be in use, so they are dropped from the cache but not freed.
    cache.layouts.clear();
    ++cache.generation;
}
