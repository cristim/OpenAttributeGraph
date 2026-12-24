//
//  Graph.cpp
//  OpenAttributeGraphCxx

#include <OpenAttributeGraphCxx/Graph/Graph.hpp>
#include <OpenAttributeGraphCxx/Graph/Subgraph.hpp>
#include <OpenAttributeGraph/OAGGraphDescription.h>
#include "Trace.hpp"
#include <dispatch/dispatch.h>
#include <pthread.h>
#if OAG_TARGET_OS_DARWIN
#include <mach/mach_time.h>
#else
#include <time.h>
#endif

pthread_key_t OAG::Graph::_current_update_key;

OAG::Graph::Graph() OAG_NOEXCEPT {
    // TODO

    // libdispatch is not supported on WASI
    // Tracked via https://github.com/swiftwasm/swift/issues/5565
    #if !OAG_TARGET_OS_WASI
    static dispatch_once_t make_keys;
    dispatch_once_f(&make_keys, nullptr, [](void * _Nullable context){
        pthread_key_create(&_current_update_key, nullptr);
        OAG::Subgraph::make_current_subgraph_key();
    });
    #endif

    // TODO
}

bool OAG::Graph::deadline_passed() const OAG_NOEXCEPT {
    const uint64_t limit = deadline;
#if OAG_TARGET_OS_DARWIN
    return mach_absolute_time() >= limit;
#else
    timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return static_cast<uint64_t>(now.tv_sec) * 1000000000 + now.tv_nsec >= limit;
#endif
}

void OAG::Graph::all_start_profiling(uint32_t) OAG_NOEXCEPT {
    // TODO
}
void OAG::Graph::all_stop_profiling() OAG_NOEXCEPT {
    // TODO
}
void OAG::Graph::start_profiling(uint32_t) OAG_NOEXCEPT {
    // TODO
}
void OAG::Graph::stop_profiling() OAG_NOEXCEPT {
    // TODO
}

namespace {
void *frame_of(void *value) {
    return reinterpret_cast<void *>(reinterpret_cast<uintptr_t>(value) & ~static_cast<uintptr_t>(1));
}
}

OAG::Graph::UpdateScope::UpdateScope(Graph *graph, OAGGraphRef ref) OAG_NOEXCEPT :
_graph(graph),
_context(ref != nullptr ? &ref->context : nullptr),
_previous(nullptr),
_outermost(false) {
    if (_graph == nullptr) return;
    _outermost = !graph->thread_is_updating();
    if (_outermost) ++graph->transactions;
    _previous = pthread_getspecific(current_key());
    pthread_setspecific(current_key(), this);
    if (_outermost) OAG::trace::emit_graph(_graph, &OAGTrace::begin_update_graph);
}

OAG::Graph::UpdateScope::~UpdateScope() OAG_NOEXCEPT {
    if (_graph == nullptr) return;
    if (_outermost) OAG::trace::emit_graph(_graph, &OAGTrace::end_update_graph);
    pthread_setspecific(current_key(), _previous);
}

bool OAG::Graph::updates_are_hidden() OAG_NOEXCEPT {
    void *value = pthread_getspecific(current_key());
    return value != frame_of(value);
}

// GUESS: hiding the updates changes what reads record, not whether the thread is updating.
const bool OAG::Graph::thread_is_updating() const OAG_NOEXCEPT {
    for (void *value = pthread_getspecific(current_key()); value != nullptr;) {
        auto *scope = static_cast<const UpdateScope *>(frame_of(value));
        if (scope->_graph == this) return true;
        value = scope->_previous;
    }
    return false;
}

const OAG::Graph *OAG::Graph::updating_graph() OAG_NOEXCEPT {
    for (void *value = pthread_getspecific(current_key()); value != nullptr;) {
        auto *scope = static_cast<const UpdateScope *>(frame_of(value));
        if (scope->_graph != nullptr) return scope->_graph;
        value = scope->_previous;
    }
    return nullptr;
}

const bool OAG::Graph::is_context_updating(const OAG::Graph::Context &context) const OAG_NOEXCEPT {
    for (void *value = pthread_getspecific(current_key()); value != nullptr;) {
        auto *scope = static_cast<const UpdateScope *>(frame_of(value));
        if (scope->_context == &context) return true;
        value = scope->_previous;
    }
    return false;
}
