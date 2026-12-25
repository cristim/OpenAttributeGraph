//
//  OAGAttribute.cpp
//  OpenAttributeGraphCxx

#include <OpenAttributeGraph/OAGAttribute.h>
#include <OpenAttributeGraph/OAGComparison.h>
#include <OpenAttributeGraph/OAGSubgraph.h>
#include <OpenAttributeGraphCxx/Attribute/AttributeID.hpp>
#include <OpenAttributeGraphCxx/Graph/Graph.hpp>
#include <OpenAttributeGraphCxx/Misc/assert.hpp>
#include <OpenAttributeGraphCxx/Runtime/metadata.hpp>
#include <algorithm>
#include <cstdlib>
#include <optional>
#include <pthread.h>
#include <unordered_set>
#include <vector>

const OAGAttribute OAGAttributeNil = OAGAttribute(OAG::AttributeID::Kind::Null);

extern "C" const void *OAGSwiftRuleValueMetadata(long index);
extern "C" const void *OAGSwiftRuleBodyMetadata(long index);
extern "C" uint32_t OAGSwiftRuleFlags(long index);
extern "C" void OAGSwiftUpdateRule(long index, void *body, OAGAttribute attribute);

namespace {
thread_local OAGAttribute updatingAttribute = OAGAttributeNil;
// The rule being updated was evaluated before and is evaluated again because an input of it changed.
thread_local bool updatingAttributeWasStale = false;
}

OAGAttribute OAGGraphGetCurrentAttribute(void) {
    return updatingAttribute;
}

// Used by the Swift side of this library (Graph.swift) when a rule runs through a main thread handler, possibly on
// another thread: makes `attribute` the attribute being updated on the calling thread and returns the previous one.
extern "C" OAGAttribute OAGGraphExchangeUpdatingAttribute(OAGAttribute attribute) {
    const OAGAttribute previous = updatingAttribute;
    updatingAttribute = attribute;
    return previous;
}

// True while a rule that has a value from an earlier evaluation is evaluated again because an input changed. Rules
// read it (with `changed` and `hasValue`) to decide whether to redo their work, including work that depends on state
// the graph does not see, such as the boxes of dynamic properties.
bool OAGGraphCurrentAttributeWasModified(void) {
    return updatingAttributeWasStale;
}

namespace {
// What a rule read. Offset attributes are told apart by their source and the bytes they cover, not by their id: a rule
// can create a new one for the same member in every update.
struct ReadKey {
    OAGAttribute attribute;
    uint64_t offset;
    // kWhole when the attribute itself was read.
    uint64_t size;

    bool operator==(const ReadKey &other) const {
        return attribute == other.attribute && offset == other.offset && size == other.size;
    }
};
constexpr uint64_t kWhole = UINT64_MAX;

struct ObservedGeneration {
    OAGAttribute owner;
    // What the owner read: the attribute itself, or one with an offset or an indirect one that leads to it.
    ReadKey readAs;
    ObservedGeneration *next;
    // The generation of the input when the owner last read it, the update of that read, and the generation the
    // owner had read before that update.
    uint64_t generation = 0;
    uint64_t update = 0;
    uint64_t previousGeneration = 0;
    // The latest update in which the owner read the input, and in which anyInputsChanged reported it.
    uint64_t read = 0;
    uint64_t heard = 0;
    // Added with OAGGraphAddInput: the owner depends on it without reading it.
    bool added = false;

    // Called once the owner has seen `current` in `ownerUpdate`. Every read in one update gets the same answer:
    // changed since the owner's earlier updates.
    bool observe(uint64_t current, uint64_t ownerUpdate) {
        if (update != ownerUpdate) {
            update = ownerUpdate;
            previousGeneration = generation;
        }
        generation = current;
        return previousGeneration != current;
    }
};

struct StoredAttribute {
    OAGAttribute id;
    const OAG::swift::metadata *type;
    void *storage;
    bool hasValue;
    long ruleIndex;
    void *body;
    const OAG::swift::metadata *bodyType;
    bool updating;
    // Rules must evaluate on first read and after inputs change. Their initialized
    // output remains available during evaluation, including when a stateful rule
    // compares with or keeps its previous output.
    bool needsEvaluation;
    OAGAttribute parent;
    OAGAttribute dependency;
    uint64_t offset;
    uint64_t generation;
    ObservedGeneration *observers;
    OAGSubgraphRef subgraph;
    OAGGraphRef graph;
    StoredAttribute *next;
    OAGAttribute defaultSource = OAGAttributeNil;
    // The flags set with OAGGraphSetFlags (SwiftUI marks attributes as transactional, removable, ...).
    uint8_t flags = 0;
    // The rule ran since the attribute was created or its value was last invalidated, whether or not it produced a
    // value. Together with needsEvaluation it tells a subgraph update which flagged attributes still have to run.
    bool evaluated = false;
    // The subgraph of the attribute was invalidated: the attribute no longer takes part in subgraph updates.
    bool subgraphInvalid = false;
    // The subgraph of the attribute was released. Attributes outlive their subgraph here, and a rule that still reads
    // one must not be handed the freed subgraph (or a new one allocated at the same address).
    bool subgraphReleased = false;
    // Holds a value set from outside. Its body, if it does anything, runs only without a value or after an invalidation.
    bool external = false;
    // Number of the latest evaluation of the rule, the running one while it is updating.
    uint64_t update = 0;
    // The inputs of the rule: each attribute it observes, with its record in that attribute's observers.
    std::vector<std::pair<StoredAttribute *, ObservedGeneration *>> inputs;
    // What OAGGraphGetAttributeInfo hands out; created on first use and kept for the life of the attribute.
    OAGAttributeType *typeInfo = nullptr;
    // The number of bytes an offset attribute covers, 0 if it was created without one.
    uint64_t size = 0;
};

pthread_mutex_t attributeLock = PTHREAD_MUTEX_INITIALIZER;
StoredAttribute *attributes = nullptr;
uint64_t updateCount = 0;
// Attributes are never removed and their ids are consecutive multiples of kAttributeIDStride, so a lookup, which
// every read and write does, is an index into this table. Slot 0 belongs to no attribute.
constexpr uint32_t kAttributeIDStride = 4;
std::vector<StoredAttribute *> attributeTable{nullptr};

StoredAttribute *findAttribute(OAGAttribute id) {
    const size_t value = static_cast<size_t>(id);
    const size_t index = value / kAttributeIDStride;
    if (value % kAttributeIDStride != 0 || index >= attributeTable.size()) return nullptr;
    return attributeTable[index];
}

// Called with attributeLock held. Gives the attribute its id and makes it findable.
void registerAttribute(StoredAttribute *entry) {
    entry->id = static_cast<OAGAttribute>(attributeTable.size() * kAttributeIDStride);
    attributeTable.push_back(entry);
    entry->next = attributes;
    attributes = entry;
}

// A value taken out of an attribute to be destroyed once attributeLock is released: destroying a value can run
// arbitrary deinitializers (releasing a Swift object whose deinit invalidates a subgraph, for one), and those use the
// graph, so they must not run under the lock.
struct TakenValue {
    const OAG::swift::metadata *type = nullptr;
    void *buffer = nullptr;
    void destroy() {
        if (buffer == nullptr) return;
        type->vw_destroy(reinterpret_cast<swift::OpaqueValue *>(buffer));
        free(buffer);
        buffer = nullptr;
    }
};

TakenValue allocate_value(const OAG::swift::metadata *type) {
    const auto *witnesses = type->getValueWitnesses();
    TakenValue value;
    value.type = type;
    if (posix_memalign(&value.buffer, std::max<size_t>(witnesses->getAlignment(), sizeof(void *)),
                       std::max<size_t>(witnesses->getStride(), 1)) != 0) {
        OAG::precondition_failure("attribute value allocation failure");
    }
    return value;
}

TakenValue take_value(const OAG::swift::metadata *type, void *storage) {
    TakenValue taken = allocate_value(type);
    type->vw_initializeWithTake(reinterpret_cast<swift::OpaqueValue *>(taken.buffer),
                                reinterpret_cast<swift::OpaqueValue *>(storage));
    return taken;
}

TakenValue copy_value(const OAG::swift::metadata *type, void *storage) {
    TakenValue copy = allocate_value(type);
    type->vw_initializeWithCopy(reinterpret_cast<swift::OpaqueValue *>(copy.buffer),
                                reinterpret_cast<swift::OpaqueValue *>(storage));
    return copy;
}

// Called with attributeLock held. Moves the value of the attribute out (the attribute has no value afterwards).
TakenValue take_value_locked(StoredAttribute *entry) {
    if (!entry->hasValue) return {};
    entry->hasValue = false;
    return take_value(entry->type, entry->storage);
}

// Where the value of an attribute is stored: offset and indirect attributes use the storage of their source.
struct ValuePlace {
    StoredAttribute *owner;
    void *address;
};

// Called with attributeLock held.
ValuePlace find_value_place(OAGAttribute attribute) {
    uint64_t offset = 0;
    auto *owner = findAttribute(attribute);
    while (owner != nullptr && owner->parent != OAGAttributeNil) {
        offset += owner->offset;
        owner = findAttribute(owner->parent);
    }
    return {owner, owner != nullptr ? static_cast<char *>(owner->storage) + offset : nullptr};
}

// Called with attributeLock held.
ReadKey read_key(OAGAttribute attribute) {
    ReadKey key{attribute, 0, kWhole};
    // An indirect attribute (one with a default source) stands for itself, as its source can change.
    for (auto *entry = findAttribute(attribute);
         entry != nullptr && entry->parent != OAGAttributeNil && entry->defaultSource == OAGAttributeNil;
         entry = findAttribute(entry->parent)) {
        if (key.size == kWhole) key.size = entry->size;
        key.offset += entry->offset;
        key.attribute = entry->parent;
    }
    return key;
}

// Called with attributeLock held.
ObservedGeneration *findOrAddObserver(StoredAttribute *input, StoredAttribute *owner, OAGAttribute attribute) {
    const ReadKey readAs = read_key(attribute);
    auto **cursor = &input->observers;
    while (*cursor != nullptr && ((*cursor)->owner != owner->id || !((*cursor)->readAs == readAs))) {
        cursor = &(*cursor)->next;
    }
    if (*cursor == nullptr) {
        *cursor = new ObservedGeneration{owner->id, readAs, nullptr};
        owner->inputs.emplace_back(input, *cursor);
    }
    return *cursor;
}

// Called with attributeLock held. A changed input makes every cached rule that
// observed it stale, including rules that depend on those rules transitively.
void invalidateObservers(StoredAttribute *source) {
    std::vector<OAGAttribute> pending{source->id};
    std::unordered_set<uint64_t> visited;
    while (!pending.empty()) {
        const OAGAttribute id = pending.back();
        pending.pop_back();
        if (!visited.insert(static_cast<uint64_t>(id)).second) continue;
        auto *input = findAttribute(id);
        if (input == nullptr) continue;
        for (auto *observer = input->observers; observer != nullptr; observer = observer->next) {
            auto *rule = findAttribute(observer->owner);
            if (rule == nullptr || rule->updating) continue;
            rule->needsEvaluation = true;
            pending.push_back(rule->id);
        }
    }
}

// Called with attributeLock held. A rule gives up its value and produces a new one on the next read. An external
// attribute may have nothing to produce one, so it keeps its value and counts as changed.
TakenValue invalidate_value_locked(StoredAttribute *entry) {
    TakenValue taken;
    if (entry->ruleIndex != 0 && !entry->external) {
        taken = take_value_locked(entry);
        entry->evaluated = false;
    } else {
        ++entry->generation;
        entry->needsEvaluation = entry->external;
    }
    invalidateObservers(entry);
    return taken;
}

// Called with attributeLock held. A value set from outside stands: a pending run of an external body, which an
// invalidation asks for, must not replace it.
void keep_set_value(StoredAttribute *entry) {
    if (entry->external && !entry->updating) entry->needsEvaluation = false;
}

// Called with attributeLock held. True if `entry` is `rule` or observes it, also through others.
bool depends_on(StoredAttribute *entry, const StoredAttribute *rule) {
    std::vector<StoredAttribute *> pending{entry};
    std::unordered_set<StoredAttribute *> visited;
    while (!pending.empty()) {
        auto *next = pending.back();
        pending.pop_back();
        if (next == rule) return true;
        if (!visited.insert(next).second) continue;
        for (const auto &record : next->inputs) pending.push_back(record.first);
    }
    return false;
}

// Called with attributeLock held, after an evaluation of the rule. A rule that heard of a change of an input and did
// not read it may have given that input up. It is dropped only if it depends on the rule: the two would make each other
// stale for ever. Any other stays, as the rule may act on the change without reading.
void drop_given_up_inputs(StoredAttribute *rule) {
    auto &inputs = rule->inputs;
    inputs.erase(std::remove_if(inputs.begin(), inputs.end(), [rule](const auto &record) {
        auto [input, observer] = record;
        if (observer->added || observer->heard != rule->update || observer->read == rule->update) return false;
        if (!depends_on(input, rule)) return false;
        auto **cursor = &input->observers;
        while (*cursor != observer) cursor = &(*cursor)->next;
        *cursor = observer->next;
        delete observer;
        return true;
    }), inputs.end());
}

OAGAttribute create_offset_attribute(OAGAttribute attribute, uint64_t offset, std::optional<uint64_t> size,
                                     OAGAttribute defaultSource = OAGAttributeNil) {
    pthread_mutex_lock(&attributeLock);
    if (findAttribute(attribute) == nullptr) {
        pthread_mutex_unlock(&attributeLock);
        return OAGAttributeNil;
    }
    auto *entry = new StoredAttribute{0, nullptr, nullptr, false, 0,
                                      nullptr, nullptr, false, false, attribute, OAGAttributeNil, offset,
                                      0, nullptr, nullptr, nullptr, nullptr, defaultSource};
    entry->size = size.value_or(0);
    registerAttribute(entry);
    pthread_mutex_unlock(&attributeLock);
    return entry->id;
}
}

OAGAttribute OAGGraphCreateOffsetAttribute(OAGAttribute attribute, long offset) {
    return create_offset_attribute(attribute, offset, std::nullopt);
}

OAGAttribute OAGGraphCreateOffsetAttribute2(OAGAttribute attribute, long offset, uint64_t size) {
    return create_offset_attribute(attribute, offset, std::optional(size));
}

namespace {
OAGAttribute create_indirect_attribute(OAGAttribute attribute, std::optional<uint64_t> size) {
    return create_offset_attribute(attribute, 0, size, attribute);
}
}

OAGAttribute OAGGraphCreateIndirectAttribute(OAGAttribute attribute) {
    return create_indirect_attribute(attribute, std::nullopt);
}

OAGAttribute OAGGraphCreateIndirectAttribute2(OAGAttribute attribute, uint64_t size) {
    return create_indirect_attribute(attribute, std::optional(size));
}

OAGAttributeFlags OAGGraphGetFlags(OAGAttribute attribute) {
    const OAG::AttributeID id = OAG::AttributeID(attribute);
    id.checkIsDirect();
    pthread_mutex_lock(&attributeLock);
    auto *entry = findAttribute(attribute);
    const uint8_t flags = entry != nullptr ? entry->flags : 0;
    pthread_mutex_unlock(&attributeLock);
    return static_cast<OAGAttributeFlags>(flags);
}

void OAGGraphSetFlags(OAGAttribute attribute, OAGAttributeFlags flags) {
    const OAG::AttributeID id = OAG::AttributeID(attribute);
    id.checkIsDirect();
    pthread_mutex_lock(&attributeLock);
    auto *entry = findAttribute(attribute);
    if (entry != nullptr) entry->flags = static_cast<uint8_t>(flags);
    pthread_mutex_unlock(&attributeLock);
}

// The attributes that subgraph updates, applies and dirty checks work on (see OAGSubgraph.cpp).
std::vector<OAGAttribute> OAGAttributesOfSubgraphs(const std::vector<OAGSubgraphRef> &subgraphs, OAGAttributeFlags flags,
                                                   bool onlyDirty) {
    std::vector<OAGAttribute> result;
    pthread_mutex_lock(&attributeLock);
    for (auto *entry = attributes; entry != nullptr; entry = entry->next) {
        if (entry->subgraph == nullptr || entry->subgraphInvalid || (entry->flags & flags) == 0) continue;
        if (std::find(subgraphs.begin(), subgraphs.end(), entry->subgraph) == subgraphs.end()) continue;
        if (onlyDirty) {
            const bool isRule = entry->ruleIndex != 0 && entry->body != nullptr;
            if (!isRule || entry->updating || (entry->evaluated && !entry->needsEvaluation)) continue;
        }
        result.push_back(entry->id);
    }
    pthread_mutex_unlock(&attributeLock);
    // The list is newest first; evaluate in creation order, as inputs are created before the rules that read them.
    std::reverse(result.begin(), result.end());
    return result;
}

void OAGAttributesInvalidateSubgraph(OAGSubgraphRef subgraph) {
    pthread_mutex_lock(&attributeLock);
    for (auto *entry = attributes; entry != nullptr; entry = entry->next) {
        if (entry->subgraph == subgraph) entry->subgraphInvalid = true;
    }
    pthread_mutex_unlock(&attributeLock);
}

void OAGAttributesForgetSubgraph(OAGSubgraphRef subgraph) {
    pthread_mutex_lock(&attributeLock);
    for (auto *entry = attributes; entry != nullptr; entry = entry->next) {
        if (entry->subgraph != subgraph) continue;
        entry->subgraph = nullptr;
        entry->subgraphInvalid = true;
        entry->subgraphReleased = true;
    }
    pthread_mutex_unlock(&attributeLock);
}

OAGTypeID OAGAttributeValueType(OAGAttribute attribute) {
    pthread_mutex_lock(&attributeLock);
    auto *entry = findAttribute(attribute);
    const OAGTypeID type = entry != nullptr ? reinterpret_cast<OAGTypeID>(entry->type) : nullptr;
    pthread_mutex_unlock(&attributeLock);
    return type;
}

void OAGGraphAddInput(OAGAttribute attribute1, OAGAttribute attribute2, OAGInputOptions options, long token) {
    const OAG::AttributeID id = OAG::AttributeID(attribute1);
    id.checkIsDirect();
    // The rule depends on the input even if it never reads it (an explicit input is a signal): a change of the
    // input makes the rule stale like a read dependency does.
    pthread_mutex_lock(&attributeLock);
    auto *input = findAttribute(attribute2);
    auto *owner = findAttribute(attribute1);
    if (input != nullptr && owner != nullptr) {
        findOrAddObserver(input, owner, attribute2)->added = true;
    }
    pthread_mutex_unlock(&attributeLock);
}

const OAGAttributeInfo OAGGraphGetAttributeInfo(OAGAttribute attribute) {
    const OAG::AttributeID id = OAG::AttributeID(attribute);
    id.checkIsDirect();
    pthread_mutex_lock(&attributeLock);
    auto *entry = findAttribute(attribute);
    if (entry == nullptr) {
        pthread_mutex_unlock(&attributeLock);
        return { nullptr, nullptr };
    }
    if (entry->typeInfo == nullptr) {
        // The body type is the rule's; an attribute that has no rule is its own body (the value it stores).
        auto *info = static_cast<OAGAttributeType *>(calloc(1, sizeof(OAGAttributeType)));
        info->self_id = reinterpret_cast<OAGTypeID>(entry->bodyType != nullptr ? entry->bodyType : entry->type);
        info->value_id = reinterpret_cast<OAGTypeID>(entry->type);
        entry->typeInfo = info;
    }
    const OAGAttributeInfo info = { entry->typeInfo, entry->body != nullptr ? entry->body : entry->storage };
    pthread_mutex_unlock(&attributeLock);
    return info;
}

void OAGGraphMutateAttribute(OAGAttribute attribute,
                            const OAGTypeID type,
                            bool invalidating,
                            const void (*function)(const void * _Nullable context OAG_SWIFT_CONTEXT, void *body) OAG_SWIFT_CC(swift),
                            const void * _Nullable context) {
    pthread_mutex_lock(&attributeLock);
    auto *entry = findAttribute(attribute);
    if (entry == nullptr || entry->body == nullptr ||
        reinterpret_cast<OAGTypeID>(entry->bodyType) != type) {
        pthread_mutex_unlock(&attributeLock);
        return;
    }
    // The callback may access other attributes, so release the registry lock.
    pthread_mutex_unlock(&attributeLock);
    function(context, entry->body);
    if (invalidating) {
        pthread_mutex_lock(&attributeLock);
        TakenValue taken = invalidate_value_locked(entry);
        const OAGGraphRef graph = entry->graph;
        pthread_mutex_unlock(&attributeLock);
        taken.destroy();
        if (graph != nullptr && !graph->context.isInvalid() && updatingAttribute == OAGAttributeNil) {
            graph->context.notify_invalidation(attribute);
        }
    }
}

OAGAttribute OAGGraphGetIndirectDependency(OAGAttribute attribute) {
    pthread_mutex_lock(&attributeLock);
    auto *entry = findAttribute(attribute);
    const OAGAttribute dependency = entry != nullptr ? entry->dependency : OAGAttributeNil;
    pthread_mutex_unlock(&attributeLock);
    return dependency;
}

void OAGGraphSetIndirectDependency(OAGAttribute attribute1, OAGAttribute attribute2) {
    pthread_mutex_lock(&attributeLock);
    auto *entry = findAttribute(attribute1);
    if (entry != nullptr) entry->dependency = attribute2;
    pthread_mutex_unlock(&attributeLock);
}

OAGAttribute OAGGraphGetIndirectAttribute(OAGAttribute attribute) {
    pthread_mutex_lock(&attributeLock);
    auto *entry = findAttribute(attribute);
    const OAGAttribute source = entry != nullptr ? entry->parent : OAGAttributeNil;
    pthread_mutex_unlock(&attributeLock);
    return source;
}

void OAGGraphSetIndirectAttribute(OAGAttribute attribute1, OAGAttribute attribute2) {
    pthread_mutex_lock(&attributeLock);
    auto *entry = findAttribute(attribute1);
    if (entry != nullptr && entry->storage == nullptr) {
        // A detached indirect attribute reads its original source. SwiftUI uses
        // that source for default layout and preference values between children.
        entry->parent = attribute2 == OAGAttributeNil ? entry->defaultSource : attribute2;
    }
    pthread_mutex_unlock(&attributeLock);
}

namespace {
// The mode that External, the body of an attribute set from outside, declares.
bool is_equal_value(const void *lhs, const void *rhs, OAGTypeID type) {
    return OAGCompareValues(lhs, rhs, type, OAGComparisonOptionsComparisonModeEquatableAlways);
}
}

namespace {
// Swift's address of a value without data, such as Void or a rule without stored properties, is arbitrary and can be
// null. Where the Swift side always passes a value, null therefore stands for such a one.
const void *address_of_value(const void *value, const OAG::swift::metadata *type) {
    if (value != nullptr || type == nullptr || type->getValueWitnesses()->getSize() != 0) return value;
    return reinterpret_cast<const void *>(static_cast<uintptr_t>(type->getValueWitnesses()->getAlignment()));
}
}

OAGAttribute OAGGraphCreateAttribute(long index, const void *body, const void * value) {
    const bool isRule = (index & 1) != 0;
    auto *type = reinterpret_cast<const OAG::swift::metadata *>(
        isRule ? OAGSwiftRuleValueMetadata(index) : reinterpret_cast<const void *>(index));
    if (type == nullptr) return OAGAttributeNil;
    const auto *witnesses = type->getValueWitnesses();
    const size_t alignment = std::max<size_t>(witnesses->getAlignment(), sizeof(void *));
    const size_t size = std::max<size_t>(witnesses->getStride(), 1);
    void *storage = nullptr;
    if (posix_memalign(&storage, alignment, size) != 0) {
        OAG::precondition_failure("attribute allocation failure");
    }
    if (value != nullptr) {
        type->vw_initializeWithCopy(reinterpret_cast<swift::OpaqueValue *>(storage),
                                    reinterpret_cast<swift::OpaqueValue *>(const_cast<void *>(value)));
    }
    void *bodyStorage = nullptr;
    const OAG::swift::metadata *bodyType = nullptr;
    if (isRule) {
        bodyType = reinterpret_cast<const OAG::swift::metadata *>(OAGSwiftRuleBodyMetadata(index));
        body = address_of_value(body, bodyType);
    }
    if (body != nullptr && bodyType != nullptr) {
        const auto *bodyWitnesses = bodyType->getValueWitnesses();
        const size_t bodyAlignment = std::max<size_t>(bodyWitnesses->getAlignment(), sizeof(void *));
        const size_t bodySize = std::max<size_t>(bodyWitnesses->getStride(), 1);
        if (posix_memalign(&bodyStorage, bodyAlignment, bodySize) != 0) {
            OAG::precondition_failure("attribute body allocation failure");
        }
        bodyType->vw_initializeWithCopy(reinterpret_cast<swift::OpaqueValue *>(bodyStorage),
                                         reinterpret_cast<swift::OpaqueValue *>(const_cast<void *>(body)));
    }
    OAGSubgraphRef subgraph = OAGSubgraphGetCurrent();
    OAGGraphRef graph = subgraph != nullptr ? OAGSubgraphGetGraph(subgraph) : nullptr;
    auto *entry = new StoredAttribute{0, type, storage, value != nullptr, isRule ? index : 0,
                                      bodyStorage, bodyType, false, isRule && bodyStorage != nullptr,
                                      OAGAttributeNil, OAGAttributeNil, 0,
                                      value != nullptr ? 1u : 0u, nullptr, subgraph, graph, nullptr};
    entry->external = isRule && (OAGSwiftRuleFlags(index) & OAGAttributeTypeFlagsExternal) != 0;
    pthread_mutex_lock(&attributeLock);
    registerAttribute(entry);
    pthread_mutex_unlock(&attributeLock);
    return entry->id;
}

namespace {
// Reads `attribute` for the rule being updated and records it as its input `readAs`; nil only brings it up to date.
OAGValue get_value(OAGAttribute attribute, OAGAttribute readAs, OAGValueOptions options, OAGTypeID type) {
    pthread_mutex_lock(&attributeLock);
    auto *entry = findAttribute(attribute);
    // An indirect attribute with a dependency (OAGGraphSetIndirectDependency, as AnyGesture and AnyView set) is read
    // after the dependency is evaluated: the dependency's rule attaches the child outputs as the attribute's source.
    // Without this the attribute keeps its default source, and an AnyGesture never instantiates its gesture.
    if (entry != nullptr && entry->storage == nullptr && entry->dependency != OAGAttributeNil) {
        const OAGAttribute dependency = entry->dependency;
        auto *dependencyEntry = findAttribute(dependency);
        const OAGTypeID dependencyType = dependencyEntry != nullptr ? reinterpret_cast<OAGTypeID>(dependencyEntry->type) : nullptr;
        pthread_mutex_unlock(&attributeLock);
        get_value(dependency, readAs, options, dependencyType);
        pthread_mutex_lock(&attributeLock);
        entry = findAttribute(attribute);
    }
    const OAGAttribute parent = entry != nullptr ? entry->parent : OAGAttributeNil;
    const uint64_t offset = entry != nullptr ? entry->offset : 0;
    if (parent != OAGAttributeNil) {
        auto *parentEntry = findAttribute(parent);
        const OAGTypeID parentType = parentEntry != nullptr ? reinterpret_cast<OAGTypeID>(parentEntry->type) : nullptr;
        pthread_mutex_unlock(&attributeLock);
        const OAGValue base = get_value(parent, readAs, options, parentType);
        return {base.value != nullptr ? static_cast<const char *>(base.value) + offset : nullptr, base.flags};
    }
    const bool needsUpdate = entry != nullptr && (!entry->hasValue || entry->needsEvaluation) &&
                             entry->ruleIndex != 0 && entry->body != nullptr && !entry->updating;
    const bool wasStale = needsUpdate && entry->hasValue;
    if (needsUpdate) {
        entry->updating = true;
        entry->update = ++updateCount;
        entry->needsEvaluation = false;
    }
    pthread_mutex_unlock(&attributeLock);
    if (needsUpdate) {
        const OAGAttribute previous = updatingAttribute;
        const bool previousWasStale = updatingAttributeWasStale;
        updatingAttribute = attribute;
        updatingAttributeWasStale = wasStale;
        OAGSwiftUpdateRule(entry->ruleIndex, entry->body, attribute);
        updatingAttribute = previous;
        updatingAttributeWasStale = previousWasStale;
        pthread_mutex_lock(&attributeLock);
        entry->updating = false;
        entry->evaluated = true;
        drop_given_up_inputs(entry);
        pthread_mutex_unlock(&attributeLock);
    }
    pthread_mutex_lock(&attributeLock);
    entry = findAttribute(attribute);
    // Attribute.unsafeBitCast intentionally reads a single-field wrapper using the
    // field's metadata (for example ReferenceDateModifier as Date?). Keep the
    // allocation bound even when the metadata identities differ.
    const auto *requestedType = reinterpret_cast<const OAG::swift::metadata *>(type);
    const bool compatibleType = entry != nullptr && entry->hasValue && entry->type != nullptr && requestedType != nullptr &&
        (entry->type == requestedType ||
         requestedType->getValueWitnesses()->getStride() <= entry->type->getValueWitnesses()->getStride());
    const void *value = compatibleType ? entry->storage : nullptr;
    OAGChangedValueFlags flags = static_cast<OAGChangedValueFlags>(0);
    if (value != nullptr && readAs != OAGAttributeNil && updatingAttribute != attribute) {
        if (auto *owner = findAttribute(updatingAttribute); owner != nullptr) {
            auto *observer = findOrAddObserver(entry, owner, readAs);
            observer->read = owner->update;
            if (observer->observe(entry->generation, owner->update)) flags = OAGChangedValueFlagsChanged;
        }
    }
    pthread_mutex_unlock(&attributeLock);
    return OAGValue { value, flags };
}
}

const OAGValue OAGGraphGetValue(OAGAttribute attribute, OAGValueOptions options, OAGTypeID type) {
    return get_value(attribute, attribute, options, type);
}

bool OAGGraphSetValue(OAGAttribute attribute, const void *value, OAGTypeID type) {
    value = address_of_value(value, reinterpret_cast<const OAG::swift::metadata *>(type));
    if (value == nullptr) return false;
    pthread_mutex_lock(&attributeLock);
    auto *entry = findAttribute(attribute);
    const bool isPart = entry != nullptr && entry->parent != OAGAttributeNil;
    if (isPart) {
        // Evaluates the source, which has to have a value for a part of it to be set. Setting is not reading: a rule
        // that sets a part does not depend on it.
        pthread_mutex_unlock(&attributeLock);
        if (get_value(attribute, OAGAttributeNil, 0, type).value == nullptr) return false;
        pthread_mutex_lock(&attributeLock);
    }
    ValuePlace place = find_value_place(attribute);
    auto *owner = place.owner;
    if (owner == nullptr || (isPart ? !owner->hasValue : reinterpret_cast<OAGTypeID>(owner->type) != type)) {
        pthread_mutex_unlock(&attributeLock);
        return false;
    }
    if (owner->hasValue && value == place.address) {
        ++owner->generation;
        invalidateObservers(owner);
        pthread_mutex_unlock(&attributeLock);
        return true;
    }
    auto *metadata = reinterpret_cast<const OAG::swift::metadata *>(type);
    // The output of a running rule always counts as a change.
    if (owner->hasValue && !owner->updating) {
        // An == can use the graph, also to change this attribute: compare a copy without the lock.
        TakenValue current = copy_value(metadata, place.address);
        const uint64_t generation = owner->generation;
        pthread_mutex_unlock(&attributeLock);
        const bool isEqual = is_equal_value(current.buffer, value, type);
        current.destroy();
        pthread_mutex_lock(&attributeLock);
        place = find_value_place(attribute);
        // The value can be gone, or the attribute can have another source now.
        if (place.owner != owner || (isPart && !owner->hasValue)) {
            pthread_mutex_unlock(&attributeLock);
            return false;
        }
        if (isEqual && owner->hasValue && owner->generation == generation) {
            keep_set_value(owner);
            pthread_mutex_unlock(&attributeLock);
            return false;
        }
    }
    // Assigning is taking the old value out, copying the new one in and destroying the old one after the unlock.
    TakenValue replaced;
    if (owner->hasValue) replaced = take_value(metadata, place.address);
    metadata->vw_initializeWithCopy(reinterpret_cast<swift::OpaqueValue *>(place.address),
                                    reinterpret_cast<swift::OpaqueValue *>(const_cast<void *>(value)));
    owner->hasValue = true;
    keep_set_value(owner);
    ++owner->generation;
    invalidateObservers(owner);
    pthread_mutex_unlock(&attributeLock);
    replaced.destroy();
    // No invalidation callback here: setting an input only dirties the rules that read it. The callback asks the host
    // for a new transaction, and GraphHost itself sets its transaction and transactionSeed attributes at the start of
    // every transaction, so notifying from here made each transaction schedule the next one forever (100% CPU).
    // Hosts that need an update after setValue call graphDidChange themselves (ViewGraph.setSize etc.);
    // invalidateValue and mutateAttribute(invalidating:) still notify.
    return true;
}

const OAGValue OAGGraphGetInputValue(OAGAttribute attribute, OAGAttribute inputAttribute, OAGValueOptions options, const OAGTypeID type) {
    return OAGGraphGetValue(inputAttribute, options, type);
}

const void * _Nullable OAGGraphGetOutputValue(OAGTypeID type) {
    // The output of the rule being evaluated: its value from the previous evaluation, if it has one.
    if (updatingAttribute == OAGAttributeNil) return nullptr;
    pthread_mutex_lock(&attributeLock);
    auto *entry = findAttribute(updatingAttribute);
    const void *value = entry != nullptr && entry->hasValue && reinterpret_cast<OAGTypeID>(entry->type) == type
        ? entry->storage : nullptr;
    pthread_mutex_unlock(&attributeLock);
    return value;
}

void OAGGraphSetOutputValue(const void *value, const OAGTypeID type) {
    if (updatingAttribute != OAGAttributeNil) {
        OAGGraphSetValue(updatingAttribute, value, type);
    }
}

OAGValueState OAGGraphGetValueState(OAGAttribute attribute) {
    // TODO
    return {};
}

bool OAGGraphHasValue(OAGAttribute attribute) {
    pthread_mutex_lock(&attributeLock);
    auto *entry = findAttribute(attribute);
    const OAGAttribute parent = entry != nullptr ? entry->parent : OAGAttributeNil;
    if (parent != OAGAttributeNil) {
        pthread_mutex_unlock(&attributeLock);
        return OAGGraphHasValue(parent);
    }
    const bool hasValue = entry != nullptr && entry->hasValue;
    pthread_mutex_unlock(&attributeLock);
    return hasValue;
}

void OAGGraphUpdateValue(OAGAttribute attribute) {
    // TODO
}

void OAGGraphPrefetchValue(OAGAttribute attribute) {
    // TODO
}

void OAGGraphInvalidateValue(OAGAttribute attribute) {
    pthread_mutex_lock(&attributeLock);
    auto *entry = findAttribute(attribute);
    if (entry == nullptr) {
        pthread_mutex_unlock(&attributeLock);
        return;
    }
    TakenValue taken = invalidate_value_locked(entry);
    const OAGGraphRef graph = entry->graph;
    pthread_mutex_unlock(&attributeLock);
    taken.destroy();
    if (graph != nullptr && !graph->context.isInvalid() && updatingAttribute == OAGAttributeNil) {
        graph->context.notify_invalidation(attribute);
    }
}

void OAGGraphVerifyType(OAGAttribute attribute, OAGTypeID type) {
    // TODO
}

OAGGraphRef OAGGraphGetAttributeGraph(OAGAttribute attribute) {
    pthread_mutex_lock(&attributeLock);
    auto *entry = findAttribute(attribute);
    const OAGGraphRef graph = entry != nullptr ? entry->graph : nullptr;
    const OAGAttribute parent = entry != nullptr ? entry->parent : OAGAttributeNil;
    pthread_mutex_unlock(&attributeLock);
    return graph != nullptr || parent == OAGAttributeNil ? graph : OAGGraphGetAttributeGraph(parent);
}

OAGSubgraphRef OAGGraphGetAttributeSubgraph(OAGAttribute attribute) {
    OAGSubgraphRef subgraph = OAGGraphGetAttributeSubgraph2(attribute);
    if (subgraph == nullptr) {
        OAG::precondition_failure("no subgraph");
    }
    return subgraph;
}

_Nullable OAGSubgraphRef OAGGraphGetAttributeSubgraph2(OAGAttribute attribute) {
    pthread_mutex_lock(&attributeLock);
    auto *entry = findAttribute(attribute);
    const OAGSubgraphRef subgraph = entry != nullptr ? entry->subgraph : nullptr;
    // An attribute whose subgraph was released has none, rather than the subgraph of the attribute it belongs to.
    const OAGAttribute parent = entry != nullptr && !entry->subgraphReleased ? entry->parent : OAGAttributeNil;
    pthread_mutex_unlock(&attributeLock);
    return subgraph != nullptr || parent == OAGAttributeNil ? subgraph : OAGGraphGetAttributeSubgraph2(parent);
}

const void * OAGGraphReadCachedAttribute(long hashValue, OAGTypeID bodyType, const void *bodyPointer, OAGTypeID valueType, OAGCachedValueOptions options, OAGAttribute attribute, bool unknown) {
    // TODO
    return nullptr;
}

const void * _Nullable OAGGraphReadCachedAttributeIfExists(long hashValue, OAGTypeID bodyType, const void *bodyPointer, OAGTypeID valueType, OAGCachedValueOptions options, OAGAttribute attribute, bool unknown) {
    // TODO
    return nullptr;
}

void OAGGraphWithUpdate(
    OAGAttribute attribute,
    void (* callback)(const void *context OAG_SWIFT_CONTEXT) OAG_SWIFT_CC(swift),
    const void *context
) {
    // TODO
    callback(context);
}

// The inputs are those the rule read and those of OAGGraphAddInput: a rule whose inputs did not change may skip its
// reads, and still has to hear of the next change. drop_given_up_inputs has the exception.
bool OAGGraphAnyInputsChanged(const OAGAttribute *excluded_inputs, size_t count) {
    pthread_mutex_lock(&attributeLock);
    auto *owner = findAttribute(updatingAttribute);
    std::vector<std::pair<StoredAttribute *, ObservedGeneration *>> inputs;
    if (owner != nullptr) {
        std::vector<ReadKey> excluded;
        for (size_t index = 0; index < count; ++index) excluded.push_back(read_key(excluded_inputs[index]));
        for (const auto &[entry, observer] : owner->inputs) {
            if (entry->subgraphInvalid) continue;
            if (std::find(excluded.begin(), excluded.end(), observer->readAs) != excluded.end()) continue;
            inputs.emplace_back(entry, observer);
        }
    }
    pthread_mutex_unlock(&attributeLock);
    // Entries are never freed, and observers only after an evaluation of their owner, which is running. A stale input is brought up to date first, without counting as read.
    for (const auto &[entry, observer] : inputs) {
        get_value(entry->id, OAGAttributeNil, 0, reinterpret_cast<OAGTypeID>(entry->type));
    }
    bool changed = false;
    pthread_mutex_lock(&attributeLock);
    for (const auto &[entry, observer] : inputs) {
        if (observer->observe(entry->generation, owner->update)) {
            observer->heard = owner->update;
            changed = true;
        }
    }
    pthread_mutex_unlock(&attributeLock);
    return changed;
}
