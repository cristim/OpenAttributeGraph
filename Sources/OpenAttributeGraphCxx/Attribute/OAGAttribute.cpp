//
//  OAGAttribute.cpp
//  OpenAttributeGraphCxx

#include <OpenAttributeGraph/OAGAttribute.h>
#include <OpenAttributeGraph/OAGComparison.h>
#include <OpenAttributeGraph/OAGSubgraph.h>
#include "AttributeSnapshot.hpp"
#include "AttributeUse.hpp"
#include "../Graph/OAGTree.hpp"
#include "../Graph/Trace.hpp"
#include <OpenAttributeGraphCxx/Attribute/AttributeID.hpp>
#include <OpenAttributeGraphCxx/Data/ClosureFunction.hpp>
#include <OpenAttributeGraphCxx/Graph/Graph.hpp>
#include <OpenAttributeGraphCxx/Misc/assert.hpp>
#include <OpenAttributeGraphCxx/Runtime/metadata.hpp>
#include <algorithm>
#include <cstdlib>
#include <optional>
#include <pthread.h>
#include <unordered_map>
#include <unordered_set>
#include <utility>
#include <vector>

const OAGAttribute OAGAttributeNil = OAGAttribute(OAG::AttributeID::Kind::Null);

extern "C" const void *OAGSwiftRuleValueMetadata(long index);
extern "C" const void *OAGSwiftRuleBodyMetadata(long index);
extern "C" uint32_t OAGSwiftRuleFlags(long index);
extern "C" void OAGSwiftUpdateRule(long index, void *body, OAGAttribute attribute);
extern "C" void OAGSwiftDestroyBody(long index, void *body);
extern "C" void OAGSwiftRetainRuleType(long index);
extern "C" void OAGSwiftReleaseRuleType(long index);
extern "C" char *OAGSwiftCopyValueDescription(const void *type, const void *value);
extern "C" const void *OAGSwiftMainThreadHandlerGraph();
extern "C" void OAGSwiftRunOnMainThread(void (*function)(const void *context), const void *context);
// Implemented with the subgraphs (OAGSubgraph.cpp).
bool OAGSubgraphIsInvalidated(OAGSubgraphRef subgraph);

namespace {
thread_local OAGAttribute updatingAttribute = OAGAttributeNil;
// The rule being updated was evaluated before and is evaluated again because an input of it changed.
thread_local bool updatingAttributeWasStale = false;
// The current subgraph when that evaluation started, only ever compared; null inside Subgraph.apply.
thread_local const void *updatingSubgraph = nullptr;
// The rule whose evaluation is innermost, also while OAGGraphWithUpdate reads and outputs for another attribute.
thread_local OAGAttribute runningRule = OAGAttributeNil;
}

OAGAttribute OAGGraphGetCurrentAttribute(void) {
    return updatingAttribute;
}

// Used by the Swift side of this library (Graph.swift) when a rule runs through a main thread handler, possibly on
// another thread: makes `attribute` the attribute being updated on the calling thread and returns the previous one,
// and swaps `subgraph` with the current subgraph recorded for it and `rule` with the running rule.
extern "C" OAGAttribute OAGGraphExchangeUpdatingAttribute(OAGAttribute attribute, const void **subgraph,
                                                          OAGAttribute *rule) {
    std::swap(updatingSubgraph, *subgraph);
    std::swap(runningRule, *rule);
    return std::exchange(updatingAttribute, attribute);
}

// Used by Subgraph.apply (Subgraph.swift) with null, so that the applied subgraph owns what the body creates even if
// it was already current. Returns the previous value to restore.
extern "C" const void *OAGGraphExchangeUpdatingSubgraph(const void *subgraph) {
    return std::exchange(updatingSubgraph, subgraph);
}

// True while a rule that has a value from an earlier evaluation is evaluated again because an input changed. Rules
// read it (with `changed` and `hasValue`) to decide whether to redo their work, including work that depends on state
// the graph does not see, such as the boxes of dynamic properties.
bool OAGGraphCurrentAttributeWasModified(void) {
    return updatingAttributeWasStale;
}

namespace {
// The generation of an input when the owner last saw it, the update of that, and the generation the owner had seen
// before that update.
struct Seen {
    uint64_t generation = 0;
    uint64_t update = 0;
    uint64_t previousGeneration = 0;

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

struct ObservedGeneration {
    OAGAttribute owner;
    // What the owner read: the attribute itself, or one with an offset or an indirect one that leads to it.
    OAGAttribute readAs;
    ObservedGeneration *next;
    // By reading the value, and by reading it or asking OAGGraphAnyInputsChanged, which does not show the value.
    Seen read;
    Seen known;
    // Added with OAGGraphAddInput: an input whether or not the owner reads it.
    bool explicitInput = false;
    // The update of the owner in which a read for it last handed the value out, also while it was not running.
    uint64_t handed = 0;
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
    // The subgraph of the attribute was invalidated: the attribute no longer takes part in subgraph updates and is
    // destroyed as soon as nothing is in use.
    bool subgraphInvalid = false;
    // Holds a value set from outside. Its body, if it does anything, runs only without a value or after an invalidation.
    bool external = false;
    // Number of the latest evaluation of the rule, the running one while it is updating.
    uint64_t update = 0;
    // What OAGGraphGetAttributeInfo hands out; created on first use and kept for the life of the attribute.
    OAGAttributeType *typeInfo = nullptr;
    // The attribute is destroyed with this subgraph (see adopt_locked). Usually `subgraph`; offset and indirect
    // attributes have none and report their source's.
    OAGSubgraphRef ownerSubgraph = nullptr;
    // _destroySelf of the body was called.
    bool selfDestroyed = false;
    // The graph behind `graph`, which unlike it is never freed.
    OAG::Graph *data = nullptr;
    // Made by OAGGraphReadCachedAttribute, and the hash of its body.
    bool cached = false;
    long cacheHash = 0;
    // updateCount when the rule last became stale.
    uint64_t staleSince = 0;
    // The evaluation that was cancelled, until a later one runs to its end.
    uint64_t cancelledUpdate = 0;
    // The rule whose evaluation read this one and led to the latest evaluation.
    OAGAttribute reader = OAGAttributeNil;
    // It had a value when the latest evaluation started.
    bool hadValue = false;
    // The body was mutated and no evaluation has run to its end since.
    bool bodyModified = false;
    // The latest walks of invalidateObservers that came here and that marked this rule, which was not stale before.
    uint64_t visitedInWalk = 0;
    uint64_t markedInWalk = 0;
};

pthread_mutex_t attributeLock = PTHREAD_MUTEX_INITIALIZER;
StoredAttribute *attributes = nullptr;
uint32_t nextAttributeID = 4;
// Running rule evaluations and callbacks, on all threads.
uint32_t attributeUses = 0;
bool destructionPending = false;
bool destroyingAttributes = false;
// A destruction round was passed to a main thread handler that has not returned yet.
bool handingOver = false;
uint64_t updateCount = 0;
// updateCount when a change last could not mark a rule because that was running.
uint64_t missedMarkAt = 0;

// A trace event that arose with attributeLock held: an attribute got dirty, or, with an input, an edge.
struct PendingEvent {
    const OAG::Graph *graph;
    OAGAttribute attribute;
    OAGAttribute input;
};
thread_local std::vector<PendingEvent> pendingEvents;

void unlock_attributes() {
    pthread_mutex_unlock(&attributeLock);
    if (pendingEvents.empty()) return;
    // Taken first: a callback may use the graph and come here again.
    std::vector<PendingEvent> events;
    events.swap(pendingEvents);
    for (const PendingEvent &event : events) {
        if (event.input == OAGAttributeNil) {
            OAG::trace::emit(event.graph, &OAGTrace::set_dirty, event.attribute, true);
        } else {
            OAG::trace::emit(event.graph, &OAGTrace::add_edge, event.attribute, event.input, 0u);
        }
    }
}

// Every attribute in `attributes`, by its id. Never destroyed: threads may still use the graph while the process exits.
std::unordered_map<OAGAttribute, StoredAttribute *> &attributesByID = *new std::unordered_map<OAGAttribute, StoredAttribute *>;

StoredAttribute *findAttribute(OAGAttribute id) {
    const auto found = attributesByID.find(id);
    return found != attributesByID.end() ? found->second : nullptr;
}

// Called with attributeLock held.
void link_attribute_locked(StoredAttribute *entry) {
    entry->next = attributes;
    attributes = entry;
    attributesByID.emplace(entry->id, entry);
}

// Called with attributeLock held. The attribute that an offset or indirect one stands for, or the attribute itself.
StoredAttribute *resolve_locked(OAGAttribute id) {
    auto *entry = findAttribute(id);
    while (entry != nullptr && entry->parent != OAGAttributeNil) entry = findAttribute(entry->parent);
    return entry;
}

// Called with attributeLock held. True if reading `id` goes through `via`.
bool reads_through_locked(OAGAttribute id, OAGAttribute via) {
    for (auto *entry = findAttribute(id); entry != nullptr; entry = findAttribute(entry->parent)) {
        if (entry->id == via) return true;
    }
    return false;
}

// Called with attributeLock held, for every new value and every signal.
void count_change_locked(StoredAttribute *entry) {
    ++entry->generation;
    if (entry->data != nullptr) ++entry->data->changes;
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
    TakenValue value;
    value.type = type;
    value.buffer = malloc(std::max<size_t>(type->getValueWitnesses()->getStride(), 1));
    if (value.buffer == nullptr) OAG::precondition_failure("attribute value allocation failure");
    return value;
}

// Called with attributeLock held. Moves the value of the attribute out (the attribute has no value afterwards).
TakenValue take_value_locked(StoredAttribute *entry) {
    if (!entry->hasValue) return {};
    TakenValue taken = allocate_value(entry->type);
    entry->type->vw_initializeWithTake(reinterpret_cast<swift::OpaqueValue *>(taken.buffer),
                                       reinterpret_cast<swift::OpaqueValue *>(entry->storage));
    entry->hasValue = false;
    return taken;
}

TakenValue copy_value_locked(const StoredAttribute *entry) {
    TakenValue copy = allocate_value(entry->type);
    entry->type->vw_initializeWithCopy(reinterpret_cast<swift::OpaqueValue *>(copy.buffer),
                                       reinterpret_cast<swift::OpaqueValue *>(entry->storage));
    return copy;
}

// Called with attributeLock held.
ObservedGeneration *findOrAddObserver(StoredAttribute *input, OAGAttribute owner, OAGAttribute readAs) {
    auto **cursor = &input->observers;
    while (*cursor != nullptr && ((*cursor)->owner != owner || (*cursor)->readAs != readAs)) {
        cursor = &(*cursor)->next;
    }
    if (*cursor == nullptr) {
        *cursor = new ObservedGeneration{owner, readAs, nullptr};
        if (OAG::trace::active()) pendingEvents.push_back({input->data, owner, input->id});
    }
    return *cursor;
}

// Called with attributeLock held.
void mark_stale_locked(StoredAttribute *rule) {
    if (!rule->needsEvaluation) {
        rule->staleSince = updateCount;
        if (OAG::trace::active()) pendingEvents.push_back({rule->data, rule->id, OAGAttributeNil});
    }
    rule->needsEvaluation = true;
}

// Called with attributeLock held. A changed input makes every cached rule that
// observed it stale, including rules that depend on those rules transitively.
// `stored`: the source is a rule that stores its own output. It spares an observer whose latest evaluation started
// after the source went stale and was not handed the value: that one cannot have seen the old one. Without this, a
// rule that reads a stale input after its own evaluation, as layout rules do, is marked again. After a running rule
// was missed, which may have passed an old value on, nothing is spared. A store misses one that way too if that one was
// handed the old value or is behind a rule the store marks.
void invalidateObservers(StoredAttribute *source, bool stored = false) {
    static uint64_t walks = 0;
    const uint64_t walk = ++walks;
    std::vector<StoredAttribute *> pending{source};
    while (!pending.empty()) {
        auto *input = pending.back();
        pending.pop_back();
        if (input->visitedInWalk == walk) continue;
        input->visitedInWalk = walk;
        const bool behindMarked = input->markedInWalk == walk;
        for (auto *observer = input->observers; observer != nullptr; observer = observer->next) {
            auto *rule = findAttribute(observer->owner);
            if (rule == nullptr) continue;
            if (rule->updating) {
                if (!stored || behindMarked || observer->handed == rule->update) missedMarkAt = updateCount;
                continue;
            }
            if (stored && input == source && source->staleSince > missedMarkAt && rule->update > source->staleSince &&
                !observer->explicitInput && observer->handed != rule->update && observer->known.update != rule->update) {
                continue;
            }
            if (!rule->needsEvaluation) rule->markedInWalk = walk;
            mark_stale_locked(rule);
            if (rule->visitedInWalk != walk) pending.push_back(rule);
        }
    }
}

// Called with attributeLock held. Gives an indirect attribute another source: the rules that read through it are
// stale, and what they read counts as changed.
void set_source_locked(StoredAttribute *indirect, OAGAttribute source) {
    StoredAttribute *before = resolve_locked(indirect->parent);
    indirect->parent = source;
    if (before == nullptr) return;
    StoredAttribute *after = resolve_locked(source);
    if (after == nullptr) after = before;
    std::vector<ObservedGeneration *> moved;
    for (auto **cursor = &before->observers; *cursor != nullptr;) {
        auto *observer = *cursor;
        if (!reads_through_locked(observer->readAs, indirect->id)) {
            cursor = &observer->next;
            continue;
        }
        *cursor = observer->next;
        moved.push_back(observer);
    }
    for (auto *observer : moved) {
        auto *target = findOrAddObserver(after, observer->owner, observer->readAs);
        ObservedGeneration *next = target->next;
        const bool explicitInput = target->explicitInput || observer->explicitInput;
        const uint64_t handed = std::max(target->handed, observer->handed);
        *target = *observer;
        target->next = next;
        target->explicitInput = explicitInput;
        target->handed = handed;
        // No attribute reaches this generation.
        target->read.generation = target->known.generation = UINT64_MAX;
        target->read.previousGeneration = target->known.previousGeneration = UINT64_MAX;
        if (auto *rule = findAttribute(observer->owner); rule != nullptr) {
            if (rule->updating) {
                missedMarkAt = updateCount;
            } else {
                mark_stale_locked(rule);
                invalidateObservers(rule);
            }
        }
        delete observer;
    }
}

// Called with attributeLock held. Cancels a running rule and the rules that are evaluating it: none of them is brought
// up to date, so each stays stale.
void cancel_locked(StoredAttribute *rule) {
    for (; rule != nullptr && rule->updating && rule->cancelledUpdate != rule->update; rule = findAttribute(rule->reader)) {
        rule->cancelledUpdate = rule->update;
        if (rule->data != nullptr) ++rule->data->cancellations;
    }
}

// Called with attributeLock held, after a cancelled evaluation: what it saw for the first time is news again.
void forget_reads_locked(const StoredAttribute *rule) {
    for (auto *entry = attributes; entry != nullptr; entry = entry->next) {
        for (auto *observer = entry->observers; observer != nullptr; observer = observer->next) {
            if (observer->owner != rule->id) continue;
            for (Seen *seen : {&observer->read, &observer->known}) {
                if (seen->update == rule->update) seen->generation = seen->previousGeneration;
            }
        }
    }
}

// Called with attributeLock held, after a cancelled evaluation. A rule that ran inside it and read its old value is done,
// and reading that one alone would never ask again.
void recall_readers_locked(const StoredAttribute *rule) {
    for (auto *observer = rule->observers; observer != nullptr; observer = observer->next) {
        auto *owner = findAttribute(observer->owner);
        if (owner == nullptr || owner->updating || owner->update <= rule->update || observer->handed != owner->update) {
            continue;
        }
        mark_stale_locked(owner);
        invalidateObservers(owner);
    }
}

// Cancels the running rule if it has a value to leave in place, and tells whether it is cancelled. One that started
// without a value is never told: its readers would get nothing, so it has to run to its end.
bool cancel_update(bool onlyPastDeadline) {
    pthread_mutex_lock(&attributeLock);
    auto *rule = findAttribute(runningRule);
    const bool cancellable = rule != nullptr && rule->hadValue && rule->hasValue;
    const OAG::Graph *passed = nullptr;
    if (cancellable &&
        (!onlyPastDeadline || (rule->data != nullptr && rule->data->deadline_passed()))) {
        if (onlyPastDeadline && rule->cancelledUpdate != rule->update) passed = rule->data;
        cancel_locked(rule);
    }
    const bool cancelled = cancellable && rule->cancelledUpdate == rule->update;
    unlock_attributes();
    if (passed != nullptr) OAG::trace::emit(passed, &OAGTrace::passed_deadline);
    return cancelled;
}

// Called without attributeLock. Tells the host of `graph` about an attribute invalidated outside an update.
void notify_invalidation(OAGGraphRef graph, OAGAttribute attribute) {
    if (graph != nullptr && !graph->context.isInvalid() && updatingAttribute == OAGAttributeNil) {
        graph->context.notify_invalidation(attribute);
    }
}

// Called with attributeLock held. True if the next read of the attribute runs its rule.
bool is_stale_locked(const StoredAttribute *entry) {
    return (!entry->hasValue || entry->needsEvaluation) && entry->ruleIndex != 0 && entry->body != nullptr &&
        !entry->updating && !entry->selfDestroyed;
}

// Called with attributeLock held. True if the attribute, or a source it reads through, waits to be destroyed.
bool is_invalidated_locked(OAGAttribute id) {
    for (auto *entry = findAttribute(id); entry != nullptr; entry = findAttribute(entry->parent)) {
        if (entry->subgraphInvalid) return true;
    }
    return false;
}

void destroy_attribute(StoredAttribute *entry) {
    if (entry->body != nullptr) {
        entry->bodyType->vw_destroy(reinterpret_cast<swift::OpaqueValue *>(entry->body));
        free(entry->body);
    }
    if (entry->hasValue) entry->type->vw_destroy(reinterpret_cast<swift::OpaqueValue *>(entry->storage));
    free(entry->storage);
    while (entry->observers != nullptr) {
        auto *next = entry->observers->next;
        delete entry->observers;
        entry->observers = next;
    }
    free(entry->typeInfo);
    if (entry->ruleIndex != 0) OAGSwiftReleaseRuleType(entry->ruleIndex);
    if (entry->data != nullptr) --entry->data->nodes;
    delete entry;
}

// Called with attributeLock held, which is released while Swift code runs (_destroySelf and deinitializers). That
// code may invalidate more subgraphs; they are picked up here, and `destroyingAttributes` keeps it from re-entering.
// Entries are only removed here, so the pointers stay valid while the lock is released.
void destroy_invalidated_locked(OAGAttribute keep) {
    if (destroyingAttributes) return;
    destroyingAttributes = true;
    std::vector<StoredAttribute *> batch;
    // `keep` is checked every round: destroy() and deinitializers may invalidate what it reads through.
    while (attributeUses == 0 && destructionPending && !is_invalidated_locked(keep)) {
        batch.clear();
        // All bodies first, while the values of every invalidated attribute can still be read.
        for (auto *entry = attributes; entry != nullptr; entry = entry->next) {
            if (!entry->subgraphInvalid || entry->selfDestroyed || entry->body == nullptr) continue;
            batch.push_back(entry);
        }
        if (!batch.empty()) {
            for (auto *entry : batch) {
                // Set just before the call: until then another destroy() may still evaluate this body.
                entry->selfDestroyed = true;
                unlock_attributes();
                OAGSwiftDestroyBody(entry->ruleIndex, entry->body);
                pthread_mutex_lock(&attributeLock);
            }
            continue;
        }
        destructionPending = false;
        // An indirect attribute that outlives its source reads its original one again, as a detached one does.
        for (auto *entry = attributes; entry != nullptr; entry = entry->next) {
            if (entry->defaultSource == OAGAttributeNil || entry->subgraphInvalid) continue;
            auto *source = findAttribute(entry->parent);
            if (source != nullptr && source->subgraphInvalid) set_source_locked(entry, entry->defaultSource);
        }
        std::unordered_set<OAGAttribute> removed;
        for (auto **cursor = &attributes; *cursor != nullptr;) {
            auto *entry = *cursor;
            if (!entry->subgraphInvalid) {
                cursor = &entry->next;
                continue;
            }
            *cursor = entry->next;
            attributesByID.erase(entry->id);
            removed.insert(entry->id);
            batch.push_back(entry);
        }
        OAGTreeForgetAttributes(removed);
        for (auto *entry = attributes; entry != nullptr; entry = entry->next) {
            for (auto **cursor = &entry->observers; *cursor != nullptr;) {
                auto *observer = *cursor;
                // What was read through a destroyed attribute is no input any more, like a destroyed attribute itself.
                if (removed.count(observer->owner) == 0 && removed.count(observer->readAs) == 0) {
                    cursor = &observer->next;
                    continue;
                }
                *cursor = observer->next;
                delete observer;
            }
        }
        unlock_attributes();
        for (auto *entry : batch) destroy_attribute(entry);
        pthread_mutex_lock(&attributeLock);
    }
    destroyingAttributes = false;
}

void destroy_invalidated(const void *keep) {
    pthread_mutex_lock(&attributeLock);
    destroy_invalidated_locked(*static_cast<const OAGAttribute *>(keep));
    unlock_attributes();
}

// Called with attributeLock held.
bool is_pending_in_graph_locked(const void *graph) {
    for (auto *entry = attributes; entry != nullptr; entry = entry->next) {
        if (entry->subgraphInvalid && entry->graph == graph) return true;
    }
    return false;
}

// Called with attributeLock held, for a new attribute and the subgraph current at its creation. Inside a rule, a
// subgraph applied since the evaluation started owns it. Otherwise the rule caches it, so it lives as long as the
// rule, whoever caused the evaluation.
void adopt_locked(StoredAttribute *entry, OAGSubgraphRef current) {
    auto *rule = static_cast<const void *>(current) == updatingSubgraph ? findAttribute(updatingAttribute) : nullptr;
    entry->ownerSubgraph = rule != nullptr ? rule->ownerSubgraph : current;
    // An owner that was already invalidated never marks it. The rule's flag also covers a deallocated subgraph.
    if ((rule != nullptr && rule->subgraphInvalid) ||
        (entry->ownerSubgraph != nullptr && OAGSubgraphIsInvalidated(entry->ownerSubgraph))) {
        entry->subgraphInvalid = true;
        destructionPending = true;
    }
}

// Called with attributeLock held. A rule gives up its value and produces a new one on the next read. An external
// attribute may have nothing to produce one, so it keeps its value and counts as changed.
TakenValue invalidate_value_locked(StoredAttribute *entry) {
    TakenValue taken;
    const bool wasStale = is_stale_locked(entry);
    if (!entry->needsEvaluation) entry->staleSince = updateCount;
    if (entry->ruleIndex != 0 && !entry->external) {
        taken = take_value_locked(entry);
        entry->evaluated = false;
    } else {
        count_change_locked(entry);
        entry->needsEvaluation = entry->external;
    }
    // Before the observers, which are dirty because of it.
    if (!wasStale && is_stale_locked(entry) && OAG::trace::active()) {
        pendingEvents.push_back({entry->data, entry->id, OAGAttributeNil});
    }
    invalidateObservers(entry);
    return taken;
}

OAGAttribute create_offset_attribute(OAGAttribute attribute, uint64_t offset, std::optional<uint64_t> size,
                                     OAGAttribute defaultSource = OAGAttributeNil) {
    const OAGSubgraphRef current = OAGSubgraphGetCurrent();
    pthread_mutex_lock(&attributeLock);
    if (findAttribute(attribute) == nullptr) {
        unlock_attributes();
        return OAGAttributeNil;
    }
    auto *entry = new StoredAttribute{nextAttributeID, nullptr, nullptr, false, 0,
                                      nullptr, nullptr, false, false, attribute, OAGAttributeNil, offset,
                                      0, nullptr, nullptr, nullptr, nullptr, defaultSource};
    adopt_locked(entry, current);
    const OAGAttribute id = entry->id;
    nextAttributeID += 4;
    link_attribute_locked(entry);
    // It has no graph of its own.
    const auto *source = resolve_locked(id);
    const OAG::Graph *graph = source != nullptr ? source->data : nullptr;
    unlock_attributes();
    if (graph != nullptr) {
        OAG::trace::emit(graph, defaultSource != OAGAttributeNil ? &OAGTrace::added_indirect_attribute
                                                                 : &OAGTrace::added_attribute, id);
    }
    return id;
}
}

void OAGAttributesBeginUse() {
    pthread_mutex_lock(&attributeLock);
    ++attributeUses;
    unlock_attributes();
}

void OAGAttributesEndUse(OAGAttribute keep) {
    const void *handlerGraph = OAGSwiftMainThreadHandlerGraph();
    pthread_mutex_lock(&attributeLock);
    if (--attributeUses == 0 && destructionPending && !handingOver) {
        // Not while destroying: a read inside destroy() must not enter the handler again.
        if (handlerGraph != nullptr && !destroyingAttributes && is_pending_in_graph_locked(handlerGraph)) {
            // Set until the handler returns: it may use the graph before it calls the body, or never call it. What it
            // invalidates after the body waits for the next use.
            handingOver = true;
            unlock_attributes();
            OAGSwiftRunOnMainThread(destroy_invalidated, &keep);
            pthread_mutex_lock(&attributeLock);
            handingOver = false;
        } else {
            destroy_invalidated_locked(keep);
        }
    }
    unlock_attributes();
}

void OAGAttributesForgetSubgraph(OAGSubgraphRef subgraph) {
    pthread_mutex_lock(&attributeLock);
    for (auto *entry = attributes; entry != nullptr; entry = entry->next) {
        if (entry->ownerSubgraph == subgraph) entry->ownerSubgraph = nullptr;
        if (entry->subgraph == subgraph) entry->subgraph = entry->ownerSubgraph;
    }
    unlock_attributes();
}

// False once the attribute, or a source it reads through, is destroyed.
bool OAGAttributeExists(OAGAttribute attribute) {
    pthread_mutex_lock(&attributeLock);
    auto *entry = findAttribute(attribute);
    while (entry != nullptr && entry->parent != OAGAttributeNil) entry = findAttribute(entry->parent);
    unlock_attributes();
    return entry != nullptr;
}

#if OPENATTRIBUTEGRAPH_TEST_HOOKS
// The number of attributes observing this one.
extern "C" uint32_t OAGAttributeObserverCountForTesting(OAGAttribute attribute) {
    pthread_mutex_lock(&attributeLock);
    auto *entry = findAttribute(attribute);
    uint32_t count = 0;
    for (auto *observer = entry != nullptr ? entry->observers : nullptr; observer != nullptr; observer = observer->next) {
        ++count;
    }
    unlock_attributes();
    return count;
}
#endif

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

OAGAttribute OAGGraphCreateIndirectAttribute3(OAGAttribute attribute, uint64_t size) {
    return create_indirect_attribute(attribute, std::optional(size));
}

OAGAttributeFlags OAGGraphGetFlags(OAGAttribute attribute) {
    const OAG::AttributeID id = OAG::AttributeID(attribute);
    id.checkIsDirect();
    pthread_mutex_lock(&attributeLock);
    auto *entry = findAttribute(attribute);
    const uint8_t flags = entry != nullptr ? entry->flags : 0;
    unlock_attributes();
    return static_cast<OAGAttributeFlags>(flags);
}

void OAGGraphSetFlags(OAGAttribute attribute, OAGAttributeFlags flags) {
    const OAG::AttributeID id = OAG::AttributeID(attribute);
    id.checkIsDirect();
    pthread_mutex_lock(&attributeLock);
    auto *entry = findAttribute(attribute);
    if (entry != nullptr) entry->flags = static_cast<uint8_t>(flags);
    unlock_attributes();
}

namespace {
// Called with attributeLock held.
OAG::AttributeSnapshot snapshot_locked(const StoredAttribute *entry, const OAG::Graph *graph) {
    OAG::AttributeSnapshot snapshot{entry->id, graph};
    const auto *source = entry->parent != OAGAttributeNil ? resolve_locked(entry->id) : entry;
    if (source != nullptr && source->type != nullptr) snapshot.valueType = source->type->name(false).data;
    if (entry->bodyType != nullptr) snapshot.bodyType = entry->bodyType->name(false).data;
    snapshot.dirty = is_stale_locked(entry);
    snapshot.source = entry->parent;
    snapshot.indirect = entry->defaultSource != OAGAttributeNil;
    return snapshot;
}

// Cuts at a character boundary, so that the result stays valid UTF-8.
std::string truncated(const char *text, size_t limit) {
    std::string result = text;
    if (result.size() <= limit) return result;
    while (limit > 0 && (static_cast<unsigned char>(result[limit]) & 0xc0) == 0x80) --limit;
    result.resize(limit);
    return result + "...";
}
}

std::vector<OAG::AttributeSnapshot> OAG::attribute_snapshots(const Graph *graph, size_t valueLimit) {
    std::vector<AttributeSnapshot> result;
    // Copies, as describing a value runs client code.
    std::vector<std::pair<size_t, TakenValue>> values;
    pthread_mutex_lock(&attributeLock);
    std::unordered_map<OAGAttribute, size_t> positions;
    std::vector<const StoredAttribute *> entries;
    for (const auto *entry = attributes; entry != nullptr; entry = entry->next) entries.push_back(entry);
    // The list is newest first.
    std::reverse(entries.begin(), entries.end());
    for (const auto *entry : entries) {
        const auto *resolved = resolve_locked(entry->id);
        if (resolved == nullptr || is_invalidated_locked(entry->id)) continue;
        if (graph != nullptr && resolved->data != graph) continue;
        positions.emplace(entry->id, result.size());
        result.push_back(snapshot_locked(entry, resolved->data));
        if (valueLimit == 0 || !entry->hasValue) continue;
        TakenValue copy{entry->type, malloc(std::max<size_t>(entry->type->getValueWitnesses()->getStride(), 1))};
        if (copy.buffer == nullptr) OAG::precondition_failure("attribute value allocation failure");
        entry->type->vw_initializeWithCopy(reinterpret_cast<::swift::OpaqueValue *>(copy.buffer),
                                           reinterpret_cast<::swift::OpaqueValue *>(entry->storage));
        values.emplace_back(result.size() - 1, copy);
    }
    // The inputs that a search would follow.
    for (const auto *input : entries) {
        for (const auto *observer = input->observers; observer != nullptr; observer = observer->next) {
            const auto *owner = findAttribute(observer->owner);
            const auto position = positions.find(observer->owner);
            if (owner == nullptr || position == positions.end() || positions.count(input->id) == 0) continue;
            if (!observer->explicitInput && !owner->updating && observer->known.update != owner->update) continue;
            auto &inputs = result[position->second].inputs;
            if (std::find(inputs.begin(), inputs.end(), input->id) == inputs.end()) inputs.push_back(input->id);
        }
    }
    unlock_attributes();
    // Without values there may be no graph yet, and with that no update to hide.
    if (values.empty()) return result;
    const void *update = OAGGraphClearUpdate();
    for (auto &[position, value] : values) {
        char *text = OAGSwiftCopyValueDescription(value.type, value.buffer);
        result[position].value = truncated(text, valueLimit);
        free(text);
        value.destroy();
    }
    OAGGraphSetUpdate(update);
    return result;
}

const OAG::Graph *OAG::attribute_graph(OAGAttribute attribute) {
    pthread_mutex_lock(&attributeLock);
    const auto *entry = resolve_locked(attribute);
    const Graph *graph = entry != nullptr ? entry->data : nullptr;
    unlock_attributes();
    return graph;
}

std::vector<OAG::AttributeSnapshot> OAG::stack_snapshots() {
    std::vector<AttributeSnapshot> result;
    pthread_mutex_lock(&attributeLock);
    for (const auto *entry = findAttribute(runningRule); entry != nullptr && entry->updating;
         entry = findAttribute(entry->reader)) {
        AttributeSnapshot frame = snapshot_locked(entry, entry->data);
        frame.bodyMetadata = entry->bodyType;
        // All it ever read, as it may not have read them yet this time. Newest first in the list.
        for (const auto *input = attributes; input != nullptr; input = input->next) {
            for (const auto *observer = input->observers; observer != nullptr; observer = observer->next) {
                if (observer->owner != entry->id) continue;
                const Seen &seen = observer->known;
                // GUESS: an input that is stale and not evaluated yet counts as unchanged.
                const uint64_t before = seen.update == entry->update ? seen.previousGeneration : seen.generation;
                frame.inputs.insert(frame.inputs.begin(), observer->readAs);
                frame.changed.insert(frame.changed.begin(), before != input->generation);
            }
        }
        result.push_back(std::move(frame));
    }
    unlock_attributes();
    return result;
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
    unlock_attributes();
    // The list is newest first; evaluate in creation order, as inputs are created before the rules that read them.
    std::reverse(result.begin(), result.end());
    return result;
}

void OAGAttributesInvalidateSubgraph(OAGSubgraphRef subgraph) {
    pthread_mutex_lock(&attributeLock);
    for (auto *entry = attributes; entry != nullptr; entry = entry->next) {
        if (entry->ownerSubgraph != subgraph) continue;
        entry->subgraphInvalid = true;
        destructionPending = true;
    }
    unlock_attributes();
}

namespace {
// Called with attributeLock held. Records what a read of `attribute` would: an input of `owner` in its source and in
// the dependencies on the way there. With `reading` it is an input of that evaluation, else one whatever the rule reads.
void add_input_locked(OAGAttribute attribute, OAGAttribute owner, OAGAttribute readAs, const StoredAttribute *reading) {
    auto *entry = findAttribute(attribute);
    while (entry != nullptr) {
        if (entry->storage == nullptr && entry->dependency != OAGAttributeNil) {
            add_input_locked(entry->dependency, owner, readAs, reading);
        }
        if (entry->parent == OAGAttributeNil) break;
        entry = findAttribute(entry->parent);
    }
    if (entry == nullptr) return;
    auto *observer = findOrAddObserver(entry, owner, readAs);
    if (reading == nullptr) {
        observer->explicitInput = true;
        return;
    }
    observer->handed = reading->update;
    observer->known.observe(entry->generation, reading->update);
}
}

void OAGGraphAddInput(OAGAttribute attribute1, OAGAttribute attribute2, OAGInputOptions options, long token) {
    const OAG::AttributeID id = OAG::AttributeID(attribute1);
    id.checkIsDirect();
    // The rule depends on the input even if it never reads it (an explicit input is a signal): a change of the
    // input makes the rule stale like a read dependency does.
    pthread_mutex_lock(&attributeLock);
    if (findAttribute(attribute1) != nullptr) add_input_locked(attribute2, attribute1, attribute2, nullptr);
    unlock_attributes();
}

namespace {
// Called with attributeLock held. The attributes that a search from `start` visits, breadth first. Offset and indirect
// attributes stand for their source. The inputs of a rule are those it read in its latest evaluation and those added
// with OAGGraphAddInput.
std::vector<StoredAttribute *> search_order_locked(OAGAttribute start, OAGSearchOptions options) {
    std::vector<StoredAttribute *> entries;
    std::unordered_map<OAGAttribute, StoredAttribute *> index;
    for (auto *entry = attributes; entry != nullptr; entry = entry->next) {
        entries.push_back(entry);
        index.emplace(entry->id, entry);
    }
    // The list is newest first; visit neighbors in creation order.
    std::reverse(entries.begin(), entries.end());
    const auto resolve = [&index](OAGAttribute id) -> StoredAttribute * {
        for (auto it = index.find(id); it != index.end(); it = index.find(it->second->parent)) {
            if (it->second->subgraphInvalid) return nullptr;
            if (it->second->parent == OAGAttributeNil) return it->second;
        }
        return nullptr;
    };
    std::vector<StoredAttribute *> order;
    StoredAttribute *first = resolve(start);
    if (first == nullptr) return order;
    std::unordered_map<StoredAttribute *, std::vector<StoredAttribute *>> neighbors;
    for (auto *entry : entries) {
        StoredAttribute *input = entry->observers != nullptr ? resolve(entry->id) : nullptr;
        if (input == nullptr) continue;
        for (auto *observer = entry->observers; observer != nullptr; observer = observer->next) {
            StoredAttribute *owner = resolve(observer->owner);
            if (owner == nullptr || !(observer->explicitInput || owner->updating || observer->known.update == owner->update)) {
                continue;
            }
            if (options & OAGSearchOptionsSearchInputs) neighbors[owner].push_back(input);
            if (options & OAGSearchOptionsSearchOutputs) neighbors[input].push_back(owner);
        }
    }
    std::unordered_set<StoredAttribute *> seen{first};
    order.push_back(first);
    for (size_t position = 0; position < order.size(); ++position) {
        for (StoredAttribute *next : neighbors[order[position]]) {
            // GUESS: an attribute created outside any subgraph belongs to no graph context and is always followed.
            const bool otherGraph = next->graph != nullptr && first->graph != nullptr && next->graph != first->graph;
            if (otherGraph && !(options & OAGSearchOptionsTraverseGraphContexts)) continue;
            if (seen.insert(next).second) order.push_back(next);
        }
    }
    return order;
}
}

// The attributes and their order are fixed before the first call of the predicate, which may use the graph. Those it
// destroys are skipped.
bool OAGGraphSearch(OAGAttribute attribute,
                    OAGSearchOptions options,
                    const bool (*predicate)(const void * _Nullable context OAG_SWIFT_CONTEXT, OAGAttribute attribute) OAG_SWIFT_CC(swift),
                    const void * _Nullable context) {
    OAG::ClosureFunction<bool, OAGAttribute> body(predicate, context);
    // Keeps the entries of destroyed attributes until the search is over.
    const OAG::AttributeUse use;
    pthread_mutex_lock(&attributeLock);
    const auto order = search_order_locked(attribute, options);
    unlock_attributes();
    for (StoredAttribute *entry : order) {
        pthread_mutex_lock(&attributeLock);
        const bool destroyed = entry->subgraphInvalid;
        const OAGAttribute id = entry->id;
        unlock_attributes();
        if (!destroyed && body(id)) return true;
    }
    return false;
}

const OAGAttributeInfo OAGGraphGetAttributeInfo(OAGAttribute attribute) {
    const OAG::AttributeID id = OAG::AttributeID(attribute);
    id.checkIsDirect();
    pthread_mutex_lock(&attributeLock);
    auto *entry = findAttribute(attribute);
    if (entry == nullptr) {
        unlock_attributes();
        return { nullptr, nullptr };
    }
    if (entry->typeInfo == nullptr) {
        // The body type is the rule's; an attribute that has no rule is its own body (the value it stores).
        auto *info = static_cast<OAGAttributeType *>(calloc(1, sizeof(OAGAttributeType)));
        info->self_id = reinterpret_cast<OAGTypeID>(entry->bodyType != nullptr ? entry->bodyType : entry->type);
        info->value_id = reinterpret_cast<OAGTypeID>(entry->type);
        info->vtable = &OAGAttributeNullVTable;
        entry->typeInfo = info;
    }
    const OAGAttributeInfo info = { entry->typeInfo, entry->body != nullptr ? entry->body : entry->storage };
    unlock_attributes();
    return info;
}

void OAGGraphMutateAttribute(OAGAttribute attribute,
                            const OAGTypeID type,
                            bool invalidating,
                            const void (*function)(const void * _Nullable context OAG_SWIFT_CONTEXT, void *body) OAG_SWIFT_CC(swift),
                            const void * _Nullable context) {
    const OAG::AttributeUse use;
    pthread_mutex_lock(&attributeLock);
    auto *entry = findAttribute(attribute);
    if (entry == nullptr || entry->body == nullptr ||
        reinterpret_cast<OAGTypeID>(entry->bodyType) != type) {
        unlock_attributes();
        return;
    }
    // The callback may access other attributes, so release the registry lock.
    const OAG::Graph *data = entry->data;
    unlock_attributes();
    OAG::trace::emit(data, &OAGTrace::begin_modify, attribute);
    function(context, entry->body);
    pthread_mutex_lock(&attributeLock);
    entry->bodyModified = true;
    unlock_attributes();
    if (invalidating) {
        pthread_mutex_lock(&attributeLock);
        TakenValue taken = invalidate_value_locked(entry);
        const OAGGraphRef graph = entry->graph;
        unlock_attributes();
        taken.destroy();
        notify_invalidation(graph, attribute);
    }
    OAG::trace::emit(data, &OAGTrace::end_modify, attribute);
}

OAGAttribute OAGGraphGetIndirectDependency(OAGAttribute attribute) {
    pthread_mutex_lock(&attributeLock);
    auto *entry = findAttribute(attribute);
    const OAGAttribute dependency = entry != nullptr ? entry->dependency : OAGAttributeNil;
    unlock_attributes();
    return dependency;
}

void OAGGraphSetIndirectDependency(OAGAttribute attribute1, OAGAttribute attribute2) {
    pthread_mutex_lock(&attributeLock);
    auto *entry = findAttribute(attribute1);
    if (entry != nullptr) entry->dependency = attribute2;
    const auto *resolved = resolve_locked(attribute1);
    const OAG::Graph *graph = resolved != nullptr ? resolved->data : nullptr;
    unlock_attributes();
    if (graph != nullptr) OAG::trace::emit(graph, &OAGTrace::set_dependency, attribute1, attribute2);
}

OAGAttribute OAGGraphGetIndirectAttribute(OAGAttribute attribute) {
    pthread_mutex_lock(&attributeLock);
    auto *entry = findAttribute(attribute);
    const OAGAttribute source = entry != nullptr ? entry->parent : OAGAttributeNil;
    unlock_attributes();
    return source;
}

void OAGGraphSetIndirectAttribute(OAGAttribute attribute1, OAGAttribute attribute2) {
    // The invalidation callback looks the attribute up.
    const OAG::AttributeUse use;
    OAGGraphRef graph = nullptr;
    const OAG::Graph *traced = nullptr;
    OAGAttribute changedTo = OAGAttributeNil;
    pthread_mutex_lock(&attributeLock);
    auto *entry = findAttribute(attribute1);
    if (entry != nullptr && entry->storage == nullptr) {
        // A detached indirect attribute reads its original source. SwiftUI uses
        // that source for default layout and preference values between children.
        const OAGAttribute source = attribute2 == OAGAttributeNil ? entry->defaultSource : attribute2;
        // A source that reads through the attribute itself would never end.
        if (source != entry->parent && !reads_through_locked(source, attribute1)) {
            set_source_locked(entry, source);
            auto *resolved = resolve_locked(attribute1);
            graph = resolved != nullptr ? resolved->graph : nullptr;
            traced = resolved != nullptr ? resolved->data : nullptr;
            changedTo = source;
        }
    }
    unlock_attributes();
    if (traced != nullptr) OAG::trace::emit(traced, &OAGTrace::set_source, attribute1, changedTo);
    notify_invalidation(graph, attribute1);
}

namespace {
// Swift's address of a value without data, such as Void or a rule without stored properties, is arbitrary and can be
// null. Where the Swift side always passes a value, null therefore stands for such a one.
const void *address_of_value(const void *value, const OAG::swift::metadata *type) {
    if (value != nullptr || type == nullptr || type->getValueWitnesses()->getSize() != 0) return value;
    return reinterpret_cast<const void *>(static_cast<uintptr_t>(type->getValueWitnesses()->getAlignment()));
}

// The mode that External, the body of an attribute set from outside, declares.
bool is_equal_value(const void *lhs, const void *rhs, OAGTypeID type) {
    return OAGCompareValues(lhs, rhs, type, OAGComparisonOptionsComparisonModeEquatableAlways);
}
}

namespace {
OAGAttribute create_attribute(long index, const void *body, const void *value, OAGSubgraphRef subgraph) {
    const bool isRule = (index & 1) != 0;
    auto *type = reinterpret_cast<const OAG::swift::metadata *>(
        isRule ? OAGSwiftRuleValueMetadata(index) : reinterpret_cast<const void *>(index));
    if (type == nullptr) return OAGAttributeNil;
    if (subgraph == nullptr) {
        OAG::precondition_failure("attempting to create attribute with no subgraph: %s", type->name(false).data);
    }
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
    if (isRule) OAGSwiftRetainRuleType(index);
    OAGGraphRef graph = OAGSubgraphGetGraph(subgraph);
    auto *entry = new StoredAttribute{0, type, storage, value != nullptr, isRule ? index : 0,
                                      bodyStorage, bodyType, false, isRule && bodyStorage != nullptr,
                                      OAGAttributeNil, OAGAttributeNil, 0,
                                      value != nullptr ? 1u : 0u, nullptr, subgraph, graph, nullptr};
    entry->data = graph != nullptr ? &graph->context.get_graph() : nullptr;
    if (entry->data != nullptr) {
        ++entry->data->nodes;
        ++entry->data->createdNodes;
    }
    entry->external = isRule && (OAGSwiftRuleFlags(index) & OAGAttributeTypeFlagsExternal) != 0;
    // Its value comes from outside: only a read without a value, or an invalidation, runs its body.
    if (entry->external) {
        entry->needsEvaluation = false;
        entry->evaluated = true;
    }
    pthread_mutex_lock(&attributeLock);
    entry->id = nextAttributeID;
    nextAttributeID += 4;
    link_attribute_locked(entry);
    adopt_locked(entry, subgraph);
    const OAGAttribute id = entry->id;
    // Before the unlock, so that a destruction cannot come first.
    OAGTreeAddNode(id);
    const OAG::Graph *data = entry->data;
    unlock_attributes();
    OAG::trace::emit(data, &OAGTrace::added_attribute, id);
    return id;
}
}

void OAGGraphSetIndirectAttribute2(OAGAttribute attribute, OAGAttribute source) {
    OAGGraphSetIndirectAttribute(attribute, source);
}

void OAGGraphResetIndirectAttribute(OAGAttribute attribute) {
    OAGGraphSetIndirectAttribute(attribute, OAGAttributeNil);
}

OAGAttribute OAGGraphCreateAttribute(long index, const void *body, const void * value) {
    return create_attribute(index, body, value, OAGSubgraphGetCurrent());
}

namespace {
// Who a read without another recorder is for: the rule being updated, unless OAGGraphClearUpdate hid it.
OAGAttribute current_reader() {
    return OAG::Graph::updates_are_hidden() ? OAGAttributeNil : updatingAttribute;
}

// Reads `attribute` and records it as the input `readAs` of `recorder`; a nil or destroyed recorder records nothing. A
// weak read of a destroyed attribute gives no value; a strong one is a programming error.
OAGValue get_value(OAGAttribute attribute, OAGAttribute readAs, OAGAttribute recorder, OAGValueOptions options,
                   OAGTypeID type, bool weak) {
    pthread_mutex_lock(&attributeLock);
    auto *entry = findAttribute(attribute);
    // Identifiers are multiples of four and never reused, so an allocated one that is missing was destroyed.
    // A rule that was destroyed before it produced a value can never produce one, so it reads like a missing one.
    const bool destroyed = entry != nullptr ? entry->selfDestroyed && !entry->hasValue
                                            : attribute != 0 && attribute % 4 == 0 && attribute < nextAttributeID;
    if (!weak && destroyed) {
        unlock_attributes();
        OAG::precondition_failure("reading destroyed attribute %u", static_cast<uint32_t>(attribute));
    }
    // Set while this read evaluates something and therefore keeps entries across unlocks.
    bool inUse = false;
    // An indirect attribute with a dependency (OAGGraphSetIndirectDependency, as AnyGesture and AnyView set) is read
    // after the dependency is evaluated: the dependency's rule attaches the child outputs as the attribute's source.
    // Without this the attribute keeps its default source, and an AnyGesture never instantiates its gesture.
    if (entry != nullptr && entry->storage == nullptr && entry->dependency != OAGAttributeNil) {
        const OAGAttribute dependency = entry->dependency;
        auto *dependencyEntry = findAttribute(dependency);
        const OAGTypeID dependencyType = dependencyEntry != nullptr ? reinterpret_cast<OAGTypeID>(dependencyEntry->type) : nullptr;
        ++attributeUses;
        inUse = true;
        unlock_attributes();
        get_value(dependency, readAs, recorder, options, dependencyType, true);
        pthread_mutex_lock(&attributeLock);
        entry = findAttribute(attribute);
    }
    const OAGAttribute parent = entry != nullptr ? entry->parent : OAGAttributeNil;
    const uint64_t offset = entry != nullptr ? entry->offset : 0;
    if (parent != OAGAttributeNil) {
        auto *parentEntry = findAttribute(parent);
        const OAGTypeID parentType = parentEntry != nullptr ? reinterpret_cast<OAGTypeID>(parentEntry->type) : nullptr;
        unlock_attributes();
        const OAGValue base = get_value(parent, readAs, recorder, options, parentType, weak);
        if (inUse) OAGAttributesEndUse(attribute);
        return {base.value != nullptr ? static_cast<const char *>(base.value) + offset : nullptr, base.flags};
    }
    const bool needsUpdate = entry != nullptr && is_stale_locked(entry);
    // An initial value is not one of an earlier evaluation.
    const bool wasStale = needsUpdate && entry->hasValue && entry->evaluated;
    if (needsUpdate) {
        entry->updating = true;
        entry->update = ++updateCount;
        entry->reader = runningRule;
        entry->hadValue = entry->hasValue;
        entry->needsEvaluation = false;
        if (!inUse) ++attributeUses;
        inUse = true;
    }
    const uint64_t generation = needsUpdate ? entry->generation : 0;
    unlock_attributes();
    if (needsUpdate) {
        const OAGAttribute previous = updatingAttribute;
        const OAG::Graph *traced = entry->data;
        // A stack is what one read on this thread evaluates, the rules it reads included.
        if (previous == OAGAttributeNil) OAG::trace::emit(traced, &OAGTrace::begin_update_stack, attribute);
        OAG::trace::emit(traced, &OAGTrace::begin_update_attribute, attribute);
        OAG::trace::emit(traced, &OAGTrace::set_dirty, attribute, false);
        const bool previousWasStale = updatingAttributeWasStale;
        const OAGAttribute previousRule = std::exchange(runningRule, attribute);
        updatingAttribute = attribute;
        updatingAttributeWasStale = wasStale;
        const void *previousSubgraph = updatingSubgraph;
        updatingSubgraph = OAGSubgraphGetCurrent();
        {
            const OAG::Graph::UpdateScope scope(entry->data, entry->graph);
            if (entry->data != nullptr) {
                ++entry->data->updates;
                if (OAGSwiftMainThreadHandlerGraph() == entry->graph &&
                    (OAGSwiftRuleFlags(entry->ruleIndex) & OAGAttributeTypeFlagsMainThread) != 0) {
                    ++entry->data->mainThreadUpdates;
                }
            }
            OAGSwiftUpdateRule(entry->ruleIndex, entry->body, attribute);
        }
        updatingAttribute = previous;
        runningRule = previousRule;
        updatingAttributeWasStale = previousWasStale;
        updatingSubgraph = previousSubgraph;
        pthread_mutex_lock(&attributeLock);
        entry->updating = false;
        if (entry->cancelledUpdate == entry->update) {
            entry->needsEvaluation = true;
            if (OAG::trace::active()) pendingEvents.push_back({entry->data, attribute, OAGAttributeNil});
            forget_reads_locked(entry);
            recall_readers_locked(entry);
            // It ran to its end and its readers have what it stored, so its next evaluation is a later one.
            if (!entry->hadValue) entry->evaluated = true;
        } else {
            entry->evaluated = true;
            entry->cancelledUpdate = 0;
            entry->bodyModified = false;
        }
        const bool changed = entry->generation != generation;
        unlock_attributes();
        OAG::trace::emit(traced, &OAGTrace::end_update_attribute, attribute, changed);
        if (previous == OAGAttributeNil) OAG::trace::emit(traced, &OAGTrace::end_update_stack, changed);
    }
    // Before the lookup below, so that it sees what the destruction left.
    if (inUse) OAGAttributesEndUse(attribute);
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
    if (entry != nullptr && value == nullptr && recorder != attribute) {
        // Having no value is news to a recorded recorder too.
        if (auto *owner = findAttribute(recorder); owner != nullptr) {
            for (auto *observer = entry->observers; observer != nullptr; observer = observer->next) {
                if (observer->owner == recorder && observer->readAs == readAs) observer->handed = owner->update;
            }
        }
    } else if (value != nullptr && recorder != attribute) {
        if (auto *owner = findAttribute(recorder); owner != nullptr) {
            // A recorder that is not running and was handed what a cancelled rule left behind would not ask it again.
            if (entry->cancelledUpdate != 0 && !owner->updating && recorder != updatingAttribute) {
                mark_stale_locked(owner);
                invalidateObservers(owner);
            }
            auto *observer = findOrAddObserver(entry, recorder, readAs);
            observer->handed = owner->update;
            // A recorder that is not running has not seen the value: its next evaluation must still find it changed.
            // One running on another thread counts as running here.
            if (owner->updating || recorder == updatingAttribute) {
                observer->known.observe(entry->generation, owner->update);
                if (observer->read.observe(entry->generation, owner->update)) flags = OAGChangedValueFlagsChanged;
            } else if (observer->read.generation != entry->generation) {
                flags = OAGChangedValueFlagsChanged;
            }
        }
    }
    unlock_attributes();
    return OAGValue { value, flags };
}
}

OAGValue OAGAttributeReadValue(OAGAttribute attribute, OAGValueOptions options, OAGTypeID type, bool weak) {
    return get_value(attribute, attribute, current_reader(), options, type, weak);
}

const OAGValue OAGGraphGetValue(OAGAttribute attribute, OAGValueOptions options, OAGTypeID type) {
    return OAGAttributeReadValue(attribute, options, type, false);
}

bool OAGGraphSetValue(OAGAttribute attribute, const void *value, OAGTypeID type) {
    // Assigning through an offset attribute runs deinitializers while the destination is being written.
    const OAG::AttributeUse use;
    value = address_of_value(value, reinterpret_cast<const OAG::swift::metadata *>(type));
    pthread_mutex_lock(&attributeLock);
    auto *entry = findAttribute(attribute);
    const OAGAttribute parent = entry != nullptr ? entry->parent : OAGAttributeNil;
    if (parent != OAGAttributeNil) {
        unlock_attributes();
        const OAGValue destination = OAGAttributeReadValue(attribute, 0, type, true);
        if (destination.value == nullptr || value == nullptr) return false;
        if (is_equal_value(destination.value, value, type)) return false;
        auto *metadata = reinterpret_cast<const OAG::swift::metadata *>(type);
        metadata->vw_assignWithCopy(
            reinterpret_cast<swift::OpaqueValue *>(const_cast<void *>(destination.value)),
            reinterpret_cast<swift::OpaqueValue *>(const_cast<void *>(value)));
        if (OAG::trace::active()) {
            pthread_mutex_lock(&attributeLock);
            const auto *resolved = resolve_locked(attribute);
            const OAG::Graph *data = resolved != nullptr ? resolved->data : nullptr;
            unlock_attributes();
            if (data != nullptr) OAG::trace::emit(data, &OAGTrace::set_value, attribute);
        }
        return true;
    }
    if (entry == nullptr || reinterpret_cast<OAGTypeID>(entry->type) != type || value == nullptr) {
        unlock_attributes();
        return false;
    }
    const OAG::Graph *data = entry->data;
    auto *destination = reinterpret_cast<swift::OpaqueValue *>(entry->storage);
    auto *source = reinterpret_cast<swift::OpaqueValue *>(const_cast<void *>(value));
    // Not an assignment from elsewhere, which marks every observer.
    const bool stored = entry->updating && updatingAttribute == attribute;
    // A cancelled rule leaves its old value in place.
    if (stored && entry->cancelledUpdate == entry->update && entry->hadValue && entry->hasValue) {
        unlock_attributes();
        return false;
    }
    if (entry->hasValue && source == destination) {
        count_change_locked(entry);
        invalidateObservers(entry, stored);
        unlock_attributes();
        OAG::trace::emit(data, &OAGTrace::set_value, attribute);
        return true;
    }
    // The output of a running rule always counts as a change.
    if (entry->hasValue && !entry->updating) {
        // An == can use the graph, also to change this attribute: compare a copy without the lock.
        TakenValue current = copy_value_locked(entry);
        const uint64_t generation = entry->generation;
        unlock_attributes();
        const bool isEqual = is_equal_value(current.buffer, value, type);
        current.destroy();
        pthread_mutex_lock(&attributeLock);
        entry = findAttribute(attribute);
        if (entry == nullptr || (isEqual && entry->hasValue && entry->generation == generation)) {
            unlock_attributes();
            return false;
        }
    }
    // Assigning is taking the old value out, copying the new one in and destroying the old one after the unlock.
    TakenValue replaced = take_value_locked(entry);
    entry->type->vw_initializeWithCopy(destination, source);
    entry->hasValue = true;
    count_change_locked(entry);
    invalidateObservers(entry, stored);
    unlock_attributes();
    OAG::trace::emit(data, &OAGTrace::set_value, attribute);
    replaced.destroy();
    // No invalidation callback here: setting an input only dirties the rules that read it. The callback asks the host
    // for a new transaction, and GraphHost itself sets its transaction and transactionSeed attributes at the start of
    // every transaction, so notifying from here made each transaction schedule the next one forever (100% CPU).
    // Hosts that need an update after setValue call graphDidChange themselves (ViewGraph.setSize etc.);
    // invalidateValue and mutateAttribute(invalidating:) still notify.
    return true;
}

const OAGValue OAGGraphGetInputValue(OAGAttribute attribute, OAGAttribute inputAttribute, OAGValueOptions options, const OAGTypeID type) {
    return get_value(inputAttribute, inputAttribute, attribute, options, type, false);
}

// GUESS: the signature and meaning. The rule depends on the attribute, brought up to date, without reading its value.
void OAGGraphRegisterDependency(OAGAttribute attribute) {
    const OAGAttribute reader = current_reader();
    if (reader == OAGAttributeNil || reader == attribute) return;
    const OAG::AttributeUse use;
    OAGGraphUpdateValue(attribute);
    pthread_mutex_lock(&attributeLock);
    if (auto *owner = findAttribute(reader)) add_input_locked(attribute, reader, attribute, owner);
    unlock_attributes();
}

const void * _Nullable OAGGraphGetOutputValue(OAGTypeID type) {
    // The output of the rule being evaluated: its value from the previous evaluation, if it has one.
    if (updatingAttribute == OAGAttributeNil) return nullptr;
    pthread_mutex_lock(&attributeLock);
    auto *entry = findAttribute(updatingAttribute);
    const void *value = entry != nullptr && entry->hasValue && reinterpret_cast<OAGTypeID>(entry->type) == type
        ? entry->storage : nullptr;
    unlock_attributes();
    return value;
}

void OAGGraphSetOutputValue(const void *value, const OAGTypeID type) {
    if (updatingAttribute != OAGAttributeNil) {
        OAGGraphSetValue(updatingAttribute, value, type);
    }
}

// The other states (pending, main references) describe parts of an update that this graph does not have.
static OAGValueState value_state_locked(OAGAttribute attribute) {
    auto *entry = findAttribute(attribute);
    OAGValueState state = OAGValueStateNone;
    // Like a read: an offset or indirect attribute has the value of its source, after its dependency has run.
    while (entry != nullptr) {
        if (entry->storage == nullptr && entry->dependency != OAGAttributeNil) {
            const OAGValueState dependency = value_state_locked(entry->dependency);
            if (dependency & OAGValueStateDirty) state |= dependency & (OAGValueStateDirty | OAGValueStateMainThread);
        }
        if (entry->parent == OAGAttributeNil) break;
        entry = findAttribute(entry->parent);
    }
    if (entry != nullptr) {
        if (is_stale_locked(entry)) state |= OAGValueStateDirty;
        if (entry->updating) state |= OAGValueStateUpdating;
        if (entry->hasValue) state |= OAGValueStateValueExists;
        if (entry->bodyModified) state |= OAGValueStateSelfModified;
        if (entry->ruleIndex != 0 && (OAGSwiftRuleFlags(entry->ruleIndex) & OAGAttributeTypeFlagsMainThread) != 0) {
            state |= OAGValueStateMainThread;
        }
    }
    return state;
}

OAGValueState OAGGraphGetValueState(OAGAttribute attribute) {
    pthread_mutex_lock(&attributeLock);
    const OAGValueState state = value_state_locked(attribute);
    unlock_attributes();
    return state;
}

bool OAGGraphHasValue(OAGAttribute attribute) {
    pthread_mutex_lock(&attributeLock);
    auto *entry = findAttribute(attribute);
    const OAGAttribute parent = entry != nullptr ? entry->parent : OAGAttributeNil;
    if (parent != OAGAttributeNil) {
        unlock_attributes();
        return OAGGraphHasValue(parent);
    }
    const bool hasValue = entry != nullptr && entry->hasValue;
    unlock_attributes();
    return hasValue;
}

void OAGGraphUpdateValue(OAGAttribute attribute) {
    // A read that records no input and hands no value out.
    get_value(attribute, attribute, OAGAttributeNil, 0, nullptr, false);
}

// GUESS: nothing here can fetch a value in the background, so it is computed at once.
void OAGGraphPrefetchValue(OAGAttribute attribute) {
    OAGGraphUpdateValue(attribute);
}

void OAGGraphInvalidateValue(OAGAttribute attribute) {
    // The invalidation callback looks the attribute up, so it has to outlive the old value's deinitializer.
    const OAG::AttributeUse use;
    pthread_mutex_lock(&attributeLock);
    // An offset or indirect attribute has no value of its own.
    auto *entry = resolve_locked(attribute);
    if (entry == nullptr) {
        unlock_attributes();
        return;
    }
    const OAGGraphRef graph = entry->graph;
    const OAGAttribute invalidated = entry->id;
    const OAG::Graph *data = entry->data;
    if (OAG::trace::active()) {
        // Before anything it causes. The use keeps the entry.
        unlock_attributes();
        OAG::trace::emit_graph(data, &OAGTrace::begin_invalidation, invalidated);
        pthread_mutex_lock(&attributeLock);
    }
    TakenValue taken = invalidate_value_locked(entry);
    unlock_attributes();
    taken.destroy();
    notify_invalidation(graph, invalidated);
    OAG::trace::emit_graph(data, &OAGTrace::end_invalidation, invalidated);
}

// GUESS: every rule of the graph gives up its value, as with OAGGraphInvalidateValue, but the host, which asked for
// it, is not called back. Values set from outside stay: nothing could produce them again.
const void OAG::Graph::value_mark_all() const OAG_NOEXCEPT {
    const OAG::AttributeUse use;
    std::vector<TakenValue> taken;
    pthread_mutex_lock(&attributeLock);
    for (auto *entry = attributes; entry != nullptr; entry = entry->next) {
        if (entry->data != this || entry->subgraphInvalid || entry->updating) continue;
        if (entry->ruleIndex != 0 && !entry->external) taken.push_back(invalidate_value_locked(entry));
    }
    unlock_attributes();
    for (auto &value : taken) value.destroy();
}

void OAGGraphVerifyType(OAGAttribute attribute, OAGTypeID type) {
    pthread_mutex_lock(&attributeLock);
    auto *entry = findAttribute(attribute);
    // An indirect attribute has the type of its source.
    while (entry != nullptr && entry->defaultSource != OAGAttributeNil) entry = findAttribute(entry->parent);
    // GUESS: an offset attribute records no type, so it passes with any.
    const bool matches = entry != nullptr &&
        (entry->parent != OAGAttributeNil || reinterpret_cast<OAGTypeID>(entry->type) == type);
    unlock_attributes();
    if (!matches) OAG::precondition_failure("attribute %u has another type", static_cast<uint32_t>(attribute));
}

OAGGraphRef OAGGraphGetAttributeGraph(OAGAttribute attribute) {
    pthread_mutex_lock(&attributeLock);
    auto *entry = findAttribute(attribute);
    const OAGGraphRef graph = entry != nullptr ? entry->graph : nullptr;
    const OAGAttribute parent = entry != nullptr ? entry->parent : OAGAttributeNil;
    unlock_attributes();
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
    const OAGAttribute parent = entry != nullptr ? entry->parent : OAGAttributeNil;
    unlock_attributes();
    return subgraph != nullptr || parent == OAGAttributeNil ? subgraph : OAGGraphGetAttributeSubgraph2(parent);
}

namespace {
// Reads of equal bodies share one attribute in the owner's subgraph. Without one it is the current one, or else
// that of the rule being updated.
OAGSubgraphRef cache_subgraph(OAGAttribute owner) {
    OAGSubgraphRef subgraph = owner != OAGAttributeNil ? OAGGraphGetAttributeSubgraph2(owner) : nullptr;
    if (subgraph == nullptr) subgraph = OAGSubgraphGetCurrent();
    return subgraph != nullptr ? subgraph : OAGGraphGetAttributeSubgraph2(updatingAttribute);
}

// Called inside an AttributeUse, which keeps the bodies while they are compared without the lock.
OAGAttribute find_cached_attribute(long hash, OAGTypeID bodyType, const void *body, OAGTypeID valueType,
                                   OAGSubgraphRef subgraph) {
    std::vector<std::pair<OAGAttribute, const void *>> candidates;
    pthread_mutex_lock(&attributeLock);
    for (auto *entry = attributes; entry != nullptr; entry = entry->next) {
        if (!entry->cached || entry->subgraphInvalid || entry->subgraph != subgraph || entry->cacheHash != hash ||
            reinterpret_cast<OAGTypeID>(entry->bodyType) != bodyType ||
            reinterpret_cast<OAGTypeID>(entry->type) != valueType) {
            continue;
        }
        candidates.emplace_back(entry->id, entry->body);
    }
    unlock_attributes();
    for (const auto &[id, other] : candidates) {
        if (OAGCompareValues(other, body, bodyType, OAGComparisonOptionsComparisonModeEquatableAlways)) return id;
    }
    return OAGAttributeNil;
}

// The input is the owner's, or without one the current reader's.
OAGValue read_cached_attribute(OAGAttribute attribute, OAGAttribute owner, OAGTypeID valueType) {
    const OAGAttribute recorder = owner != OAGAttributeNil ? owner : current_reader();
    return get_value(attribute, attribute, recorder, 0, valueType, false);
}
}

// GUESS: the options change nothing, and the flags are those of a read of the cached attribute.
const void * OAGGraphReadCachedAttribute(long hashValue, OAGTypeID bodyType, const void *bodyPointer, OAGTypeID valueType, OAGCachedValueOptions options, OAGAttribute attribute,
    OAGChangedValueFlags *changedValueFlags,
    long (*makeIndex)(const void *context OAG_SWIFT_CONTEXT, OAGGraphContextRef graphContext) OAG_SWIFT_CC(swift),
    const void *context) {
    OAGAttributesBeginUse();
    const OAGSubgraphRef subgraph = cache_subgraph(attribute);
    OAGAttribute cached = find_cached_attribute(hashValue, bodyType, bodyPointer, valueType, subgraph);
    if (cached == OAGAttributeNil) {
        // Nothing would ever free it.
        if (subgraph == nullptr) OAG::precondition_failure("no subgraph for a cached attribute");
        const long index = makeIndex(context, OAGGraphGetGraphContext(OAGSubgraphGetGraph(subgraph)));
        // The subgraph chosen here owns it, not the rule that happens to read first.
        const void *previousSubgraph = std::exchange(updatingSubgraph, nullptr);
        cached = create_attribute(index, bodyPointer, nullptr, subgraph);
        updatingSubgraph = previousSubgraph;
        OAGSwiftReleaseRuleType(index);
        pthread_mutex_lock(&attributeLock);
        if (auto *entry = findAttribute(cached); entry != nullptr) {
            entry->cached = true;
            entry->cacheHash = hashValue;
        }
        unlock_attributes();
    }
    const OAGValue result = read_cached_attribute(cached, attribute, valueType);
    *changedValueFlags = result.flags;
    // Its value is handed out, so it outlives this use even if its subgraph is gone.
    OAGAttributesEndUse(cached);
    return result.value;
}

const void * _Nullable OAGGraphReadCachedAttributeIfExists(long hashValue, OAGTypeID bodyType, const void *bodyPointer, OAGTypeID valueType, OAGCachedValueOptions options, OAGAttribute attribute,
    OAGChangedValueFlags *changedValueFlags) {
    OAGAttributesBeginUse();
    const OAGAttribute cached =
        find_cached_attribute(hashValue, bodyType, bodyPointer, valueType, cache_subgraph(attribute));
    const OAGValue result = cached != OAGAttributeNil ? read_cached_attribute(cached, attribute, valueType)
                                                      : OAGValue { nullptr, static_cast<OAGChangedValueFlags>(0) };
    *changedValueFlags = result.flags;
    OAGAttributesEndUse(cached);
    return result.value;
}

void OAGGraphCancelUpdate(void) {
    cancel_update(false);
}

bool OAGGraphCancelUpdateIfNeeded(void) {
    return cancel_update(true);
}

bool OAGGraphUpdateWasCancelled(void) {
    pthread_mutex_lock(&attributeLock);
    auto *entry = findAttribute(updatingAttribute);
    const bool cancelled = entry != nullptr && entry->hadValue && entry->cancelledUpdate != 0;
    unlock_attributes();
    return cancelled;
}

void OAGGraphWithUpdate(
    OAGAttribute attribute,
    void (* callback)(const void *context OAG_SWIFT_CONTEXT) OAG_SWIFT_CC(swift),
    const void *context
) {
    const OAG::AttributeUse use;
    const OAGAttribute previous = updatingAttribute;
    const bool previousWasStale = updatingAttributeWasStale;
    const void *previousSubgraph = updatingSubgraph;
    // What the callback reads and outputs is the attribute's, as in its rule.
    if (attribute != previous) updatingAttributeWasStale = false;
    updatingAttribute = attribute;
    updatingSubgraph = OAGSubgraphGetCurrent();
    pthread_mutex_lock(&attributeLock);
    auto *entry = resolve_locked(attribute);
    OAG::Graph *data = entry != nullptr ? entry->data : nullptr;
    const OAGGraphRef graph = entry != nullptr ? entry->graph : nullptr;
    unlock_attributes();
    {
        const OAG::Graph::UpdateScope scope(data, graph);
        callback(context);
    }
    updatingAttribute = previous;
    updatingAttributeWasStale = previousWasStale;
    updatingSubgraph = previousSubgraph;
}

namespace {
// Called with attributeLock held. The inputs of `owner` that OAGGraphAnyInputsChanged asks about.
std::vector<std::pair<StoredAttribute *, ObservedGeneration *>> inputs_locked(OAGAttribute owner,
                                                                              const OAGAttribute *excluded,
                                                                              size_t count) {
    std::vector<std::pair<StoredAttribute *, ObservedGeneration *>> inputs;
    for (auto *entry = attributes; entry != nullptr; entry = entry->next) {
        if (entry->subgraphInvalid) continue;
        for (auto *observer = entry->observers; observer != nullptr; observer = observer->next) {
            if (observer->owner != owner) continue;
            if (std::find(excluded, excluded + count, observer->readAs) != excluded + count) continue;
            inputs.emplace_back(entry, observer);
        }
    }
    return inputs;
}
}

// The inputs are all the rule ever read and those of OAGGraphAddInput: a rule whose inputs did not change may skip its
// reads, and still has to hear of the next change. An input it gave up therefore reports each change once.
bool OAGGraphAnyInputsChanged(const OAGAttribute *excluded_inputs, size_t count) {
    // Keeps the attributes across the evaluations below.
    const OAG::AttributeUse use;
    const OAGAttribute rule = updatingAttribute;
    std::vector<std::pair<OAGAttribute, OAGTypeID>> stale;
    pthread_mutex_lock(&attributeLock);
    if (findAttribute(rule) == nullptr) {
        unlock_attributes();
        return false;
    }
    for (const auto &[entry, observer] : inputs_locked(rule, excluded_inputs, count)) {
        stale.emplace_back(entry->id, reinterpret_cast<OAGTypeID>(entry->type));
    }
    unlock_attributes();
    // A stale input is brought up to date first, without counting as read. That may invalidate other inputs, and may
    // move records to another source, so they are collected again afterwards.
    for (const auto &[id, type] : stale) {
        get_value(id, id, OAGAttributeNil, 0, type, true);
    }
    bool changed = false;
    pthread_mutex_lock(&attributeLock);
    auto *owner = findAttribute(rule);
    for (const auto &[entry, observer] : inputs_locked(rule, excluded_inputs, count)) {
        changed |= observer->known.observe(entry->generation, owner->update);
    }
    unlock_attributes();
    return changed;
}
