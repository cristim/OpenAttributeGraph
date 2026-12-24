//
//  OAGTree.cpp
//  OpenAttributeGraphCxx
//
//  Copyright (C) 2026 Lubos Dolezel

#include "OAGTree.hpp"
#include <algorithm>
#include <map>
#include <pthread.h>
#include <string>
#include <unordered_map>

namespace {
struct Element {
    OAGSubgraphRef subgraph;
    uintptr_t parent;
    OAGAttribute value;
    OAGTypeID type;
    uint32_t flags;
    // All in ascending order of creation, which the iterators rely on.
    std::vector<uintptr_t> children;
    std::vector<uintptr_t> nodes;
    std::vector<uintptr_t> values;
};

struct Value {
    uintptr_t element;
    OAGTypeID type;
    OAGAttribute value;
    std::string key;
    uint32_t flags;
};

pthread_mutex_t treeLock = PTHREAD_MUTEX_INITIALIZER;
std::map<uintptr_t, Element> elements;
std::map<uintptr_t, Value> values;
// The attribute that owns a subgraph: its elements hang below the element of that attribute.
std::unordered_map<OAGSubgraphRef, OAGAttribute> owners;
uintptr_t nextRecord = 1;
// The elements begun and not ended on this thread, with their attributes.
thread_local std::vector<std::pair<uintptr_t, OAGAttribute>> openElements;

struct TreeGuard {
    TreeGuard() { pthread_mutex_lock(&treeLock); }
    ~TreeGuard() { pthread_mutex_unlock(&treeLock); }
};

uintptr_t number(const void *handle) { return reinterpret_cast<uintptr_t>(handle); }
OAGTreeElement element_handle(uintptr_t id) { return reinterpret_cast<OAGTreeElement>(id); }

// The functions below are called with treeLock held.
Element *find_element(uintptr_t id) {
    auto it = elements.find(id);
    return it != elements.end() ? &it->second : nullptr;
}

const Value *find_value(OAGTreeValue handle) {
    auto it = values.find(number(handle));
    return it != values.end() ? &it->second : nullptr;
}

uintptr_t open_element_locked() {
    for (auto it = openElements.rbegin(); it != openElements.rend(); ++it) {
        if (elements.count(it->first) != 0) return it->first;
    }
    return 0;
}

// The element that was begun last on this thread, or null when there is none or it is gone.
Element *innermost_element_locked() {
    return openElements.empty() ? nullptr : find_element(openElements.back().first);
}

// The latest element of the attribute that owns the subgraph, else the latest one it was created in, or zero.
uintptr_t owner_element_locked(OAGSubgraphRef subgraph) {
    auto owner = owners.find(subgraph);
    if (owner == owners.end()) return 0;
    uintptr_t container = 0;
    for (auto it = elements.rbegin(); it != elements.rend(); ++it) {
        const Element &element = it->second;
        if (element.subgraph == subgraph) continue;
        if (element.value == owner->second) return it->first;
        if (container == 0 && std::binary_search(element.nodes.begin(), element.nodes.end(), owner->second)) {
            container = it->first;
        }
    }
    return container;
}

bool is_below_locked(uintptr_t id, uintptr_t ancestor) {
    while (id != 0 && id != ancestor) {
        const Element *element = find_element(id);
        id = element != nullptr ? element->parent : 0;
    }
    return id == ancestor;
}

void set_parent_locked(uintptr_t id, Element &element, uintptr_t parent) {
    if (Element *old = find_element(element.parent)) {
        old->children.erase(std::remove(old->children.begin(), old->children.end(), id), old->children.end());
    }
    Element *target = find_element(parent);
    element.parent = target != nullptr ? parent : 0;
    if (target != nullptr) {
        target->children.insert(std::upper_bound(target->children.begin(), target->children.end(), id), id);
    }
}

// Its children move to its parent.
void remove_element_locked(uintptr_t id) {
    Element *element = find_element(id);
    if (element == nullptr) return;
    for (uintptr_t child : std::vector<uintptr_t>(element->children)) {
        set_parent_locked(child, elements.at(child), element->parent);
    }
    set_parent_locked(id, *element, 0);
    for (uintptr_t value : element->values) values.erase(value);
    elements.erase(id);
}

// The first item after `last`, or zero.
uintptr_t next_after(const std::vector<uintptr_t> &items, uintptr_t last) {
    auto it = std::upper_bound(items.begin(), items.end(), last);
    return it != items.end() ? *it : 0;
}
}

void OAGTreeBeginElement(OAGSubgraphRef subgraph, OAGAttribute value, OAGTypeID type, uint32_t flags) {
    const TreeGuard guard;
    // The open element of the same subgraph, else the owner's, else whatever is open.
    uintptr_t parent = open_element_locked();
    Element *open = find_element(parent);
    if (open == nullptr || open->subgraph != subgraph) {
        if (const uintptr_t owner = owner_element_locked(subgraph)) parent = owner;
    }
    const uintptr_t id = nextRecord++;
    Element &element = elements.emplace(id, Element{subgraph, 0, value, type, flags, {}, {}, {}}).first->second;
    set_parent_locked(id, element, parent);
    openElements.emplace_back(id, value);
}

void OAGTreeAddValue(OAGAttribute value, OAGTypeID type, const char *key, uint32_t flags) {
    const TreeGuard guard;
    Element *element = innermost_element_locked();
    // GUESS: a value added outside any element has nowhere to show and is dropped.
    if (element == nullptr) return;
    const uintptr_t record = nextRecord++;
    values.emplace(record, Value{openElements.back().first, type, value, key, flags});
    element->values.push_back(record);
}

void OAGTreeEndElement(OAGAttribute value) {
    // Also drops elements begun inside this one and never ended.
    for (size_t index = openElements.size(); index > 0; --index) {
        if (openElements[index - 1].second == value) {
            openElements.resize(index - 1);
            return;
        }
    }
}

void OAGTreeAddNode(OAGAttribute attribute) {
    if (openElements.empty()) return;
    const TreeGuard guard;
    if (Element *element = innermost_element_locked()) element->nodes.push_back(attribute);
}

void OAGTreeSetOwner(OAGSubgraphRef subgraph, OAGAttribute owner) {
    const TreeGuard guard;
    owners[subgraph] = owner;
    const uintptr_t parent = owner_element_locked(subgraph);
    if (parent == 0) return;
    for (auto &[id, element] : elements) {
        // The owner may itself lie below this subgraph.
        if (element.subgraph != subgraph || is_below_locked(parent, id)) continue;
        const Element *current = find_element(element.parent);
        if (current == nullptr || current->subgraph != subgraph) set_parent_locked(id, element, parent);
    }
}

// GUESS: of several top elements of a subgraph the first is its root.
OAGTreeElement OAGTreeGetRoot(OAGSubgraphRef subgraph) {
    const TreeGuard guard;
    for (const auto &[id, element] : elements) {
        if (element.subgraph != subgraph) continue;
        const Element *parent = find_element(element.parent);
        if (parent == nullptr || parent->subgraph != subgraph) return element_handle(id);
    }
    return nullptr;
}

void OAGTreeForgetSubgraphs(const std::vector<OAGSubgraphRef> &subgraphs) {
    const TreeGuard guard;
    for (OAGSubgraphRef subgraph : subgraphs) owners.erase(subgraph);
    std::vector<uintptr_t> doomed;
    for (const auto &[id, element] : elements) {
        if (std::find(subgraphs.begin(), subgraphs.end(), element.subgraph) != subgraphs.end()) doomed.push_back(id);
    }
    for (uintptr_t id : doomed) remove_element_locked(id);
}

void OAGTreeForgetAttributes(const std::unordered_set<OAGAttribute> &attributes) {
    const TreeGuard guard;
    const auto gone = [&attributes](OAGAttribute attribute) { return attributes.count(attribute) != 0; };
    for (auto it = owners.begin(); it != owners.end();) {
        it = gone(it->second) ? owners.erase(it) : std::next(it);
    }
    std::vector<uintptr_t> doomed;
    for (auto &[id, element] : elements) {
        if (gone(element.value)) doomed.push_back(id);
        element.nodes.erase(std::remove_if(element.nodes.begin(), element.nodes.end(), gone), element.nodes.end());
    }
    for (uintptr_t id : doomed) remove_element_locked(id);
    for (auto it = values.begin(); it != values.end();) {
        if (!gone(it->second.value)) {
            ++it;
            continue;
        }
        auto &records = elements.at(it->second.element).values;
        records.erase(std::remove(records.begin(), records.end(), it->first), records.end());
        it = values.erase(it);
    }
}

OAGAttribute OAGTreeElementGetValue(OAGTreeElement handle) {
    const TreeGuard guard;
    const Element *element = find_element(number(handle));
    return element != nullptr ? element->value : OAGAttributeNil;
}

OAGTypeID OAGTreeElementGetType(OAGTreeElement handle) {
    const TreeGuard guard;
    const Element *element = find_element(number(handle));
    return element != nullptr ? element->type : nullptr;
}

uint32_t OAGTreeElementGetFlags(OAGTreeElement handle) {
    const TreeGuard guard;
    const Element *element = find_element(number(handle));
    return element != nullptr ? element->flags : 0;
}

OAGTreeElement OAGTreeElementGetParent(OAGTreeElement handle) {
    const TreeGuard guard;
    const Element *element = find_element(number(handle));
    return element != nullptr ? element_handle(element->parent) : nullptr;
}

OAGTreeElementChildIterator OAGTreeElementMakeChildIterator(OAGTreeElement element) {
    return {element, 0};
}

OAGTreeElement OAGTreeElementGetNextChild(OAGTreeElementChildIterator *iterator) {
    const TreeGuard guard;
    const Element *element = find_element(number(iterator->element));
    const uintptr_t next = element != nullptr ? next_after(element->children, iterator->last) : 0;
    if (next != 0) iterator->last = next;
    return element_handle(next);
}

OAGTreeElement OAGTreeElementGetNextChild2(OAGTreeElementChildIterator *iterator) {
    const TreeGuard guard;
    const Element *element = find_element(number(iterator->element));
    if (element == nullptr) return nullptr;
    while (const uintptr_t next = next_after(element->children, iterator->last)) {
        iterator->last = next;
        if (elements.at(next).subgraph == element->subgraph) return element_handle(next);
    }
    return nullptr;
}

OAGTreeElementNodeIterator OAGTreeElementMakeNodeIterator(OAGTreeElement element) {
    return {element, 0};
}

OAGAttribute OAGTreeElementGetNextNode(OAGTreeElementNodeIterator *iterator) {
    const TreeGuard guard;
    const Element *element = find_element(number(iterator->element));
    const uintptr_t next = element != nullptr ? next_after(element->nodes, iterator->last) : 0;
    if (next == 0) return OAGAttributeNil;
    iterator->last = next;
    return static_cast<OAGAttribute>(next);
}

OAGTreeElementValueIterator OAGTreeElementMakeValueIterator(OAGTreeElement element) {
    return {element, 0};
}

OAGTreeValue OAGTreeElementGetNextValue(OAGTreeElementValueIterator *iterator) {
    const TreeGuard guard;
    const Element *element = find_element(number(iterator->element));
    const uintptr_t next = element != nullptr ? next_after(element->values, iterator->last) : 0;
    if (next != 0) iterator->last = next;
    return reinterpret_cast<OAGTreeValue>(next);
}

OAGTypeID OAGTreeValueGetType(OAGTreeValue handle) {
    const TreeGuard guard;
    const Value *value = find_value(handle);
    return value != nullptr ? value->type : nullptr;
}

OAGAttribute OAGTreeValueGetValue(OAGTreeValue handle) {
    const TreeGuard guard;
    const Value *value = find_value(handle);
    return value != nullptr ? value->value : OAGAttributeNil;
}

const char *OAGTreeValueGetKey(OAGTreeValue handle) {
    const TreeGuard guard;
    const Value *value = find_value(handle);
    return value != nullptr ? value->key.c_str() : nullptr;
}

uint32_t OAGTreeValueGetFlags(OAGTreeValue handle) {
    const TreeGuard guard;
    const Value *value = find_value(handle);
    return value != nullptr ? value->flags : 0;
}
