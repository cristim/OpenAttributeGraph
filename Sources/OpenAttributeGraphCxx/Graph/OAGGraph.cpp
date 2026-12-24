//
//  OAGGraph.cpp
//  OpenAttributeGraphCxx

#include <OpenAttributeGraph/OAGGraph.h>
#include <OpenAttributeGraphCxx/Graph/Graph.hpp>
#include <OpenAttributeGraphCxx/Misc/assert.hpp>
#include <OpenAttributeGraphCxx/Data/ClosureFunction.hpp>
#include "../Attribute/AttributeUse.hpp"
#include "Trace.hpp"
#include <new>
#include <pthread.h>

// Implemented with the subgraphs (OAGSubgraph.cpp).
void OAGSubgraphsInvalidateContext(OAGGraphContextRef context);

OAGGraphRef OAGGraphCreate() {
    return OAGGraphCreateShared(nullptr);
}

OAGGraphRef OAGGraphCreateShared(OAGGraphRef storage) {
    const CFIndex extraSize = sizeof(OAGGraphStorage)-sizeof(CFRuntimeBase);
    OAGGraphRef instance = (OAGGraphRef)_CFRuntimeCreateInstance(kCFAllocatorDefault, OAGGraphGetTypeID(), extraSize, nullptr);
    if (instance == nullptr) {
        OAG::precondition_failure("memory allocation failure.");
    }
    OAG::Graph *graph = nullptr;
    if (storage == nullptr) {
        graph = new OAG::Graph();
    } else {
        if (storage->context.isInvalid()) {
            OAG::precondition_failure("invalidated graph");
        }
        graph = &storage->context.get_graph();
        //  [graph+0x10c] += 1
    }
    new (&instance->context) OAG::Graph::Context(*graph);
    if (storage != nullptr && OAG::trace::active()) {
        OAG::trace::deliver(graph, [instance](const OAG::trace::Registration &entry) {
            if (entry.trace.created_graph != nullptr) entry.trace.created_graph(entry.context, instance);
        });
    }
    
    //  [graph+0x10c] -= 1
//    if ([graph+0x10c] == 0) {
//        delete graph
//    }
    return instance;
}

namespace {
CFRuntimeClass &graph_type_id() {
    static auto dealloc = [](const void* ptr) {
        OAGGraphRef storage = (OAGGraphRef)ptr;
        if (storage->context.isInvalid()) {
            return;
        }
        OAG::trace::context_destroyed(storage);
        // A trace callback may have invalidated it.
        if (storage->context.isInvalid()) {
            return;
        }
        storage->context.~Context();
    };
    static CFRuntimeClass klass = {
        0,
        "OAGGraphStorage",
        NULL,   // init
        NULL,   // copy
        dealloc,
        NULL,
        NULL,
        NULL,
        NULL,
        NULL,
        NULL,
        0,
    };
    return klass;
}
}

CFTypeID OAGGraphGetTypeID() {
    static CFTypeID type = _CFRuntimeRegisterClass(&graph_type_id());
    return type;
}

void OAGGraphStartProfiling(_Nullable OAGGraphRef graph) {
    if (!graph) {
        OAG::Graph::all_start_profiling(1);
        return;
    }
    if (graph->context.isInvalid()) {
        OAG::precondition_failure("invalidated graph");
    }
    graph->context.get_graph().start_profiling(1);
}

void OAGGraphStopProfiling(_Nullable OAGGraphRef graph) {
    if (!graph) {
        OAG::Graph::all_stop_profiling();
        return;
    }
    if (graph->context.isInvalid()) {
        OAG::precondition_failure("invalidated graph");
    }
    graph->context.get_graph().stop_profiling();
}

const void * _Nullable OAGGraphGetContext(OAGGraphRef graph) {
    if (graph->context.isInvalid()) {
        OAG::precondition_failure("invalidated graph");
    }
    return graph->context.get_context();
}

void OAGGraphSetContext(OAGGraphRef graph, const void * _Nullable context) {
    if (graph->context.isInvalid()) {
        OAG::precondition_failure("invalidated graph");
    }
    graph->context.set_context(context);
}

OAGGraphContextRef OAGGraphGetGraphContext(OAGGraphRef graph) {
    if (graph->context.isInvalid()) {
        OAG::precondition_failure("invalidated graph");
    }
    return reinterpret_cast<OAGGraphContextRef>(graph);
}

void OAGGraphInvalidate(OAGGraphRef graph) {
    if (graph->context.isInvalid()) {
        return;
    }
    OAGSubgraphsInvalidateContext(OAGGraphGetGraphContext(graph));
    // An observer may have invalidated the graph already.
    if (graph->context.isInvalid()) {
        return;
    }
    OAG::trace::context_destroyed(graph);
    // So may a trace callback.
    if (graph->context.isInvalid()) {
        return;
    }
    graph->context.~Context();
    graph->context.setInvalid(true);
}

void OAGGraphInvalidateAllValues(OAGGraphRef graph) {
    if (graph->context.isInvalid()) {
        OAG::precondition_failure("invalidated graph");
    }
    graph->context.get_graph().value_mark_all();
}



void OAGGraphSetInvalidationCallback(OAGGraphRef graph,
                                    const void (*_Nullable function)(const void * _Nullable context OAG_SWIFT_CONTEXT, OAGAttribute) OAG_SWIFT_CC(swift),
                                    const void * _Nullable context) {
    if (graph->context.isInvalid()) {
        OAG::precondition_failure("invalidated graph");
    }
    graph->context.set_invalidation_callback(OAG::ClosureFunction<void, OAGAttribute>(function, context));
}

void OAGGraphSetUpdateCallback(OAGGraphRef graph,
                               const void (*_Nullable function)(const void * _Nullable context OAG_SWIFT_CONTEXT) OAG_SWIFT_CC(swift),
                               const void * _Nullable context) {
    if (graph->context.isInvalid()) {
        OAG::precondition_failure("invalidated graph");
    }
    graph->context.set_update_callback(OAG::ClosureFunction<void>(function, context));
}

uint64_t OAGGraphGetCounter(OAGGraphRef graph, OAGGraphCounterQueryType query) {
    if (graph->context.isInvalid()) {
        OAG::precondition_failure("invalidated graph");
    }
    OAG::Graph::Context& context = graph->context;
    const OAG::Graph &data = context.get_graph();
    switch (query) {
        case OAGGraphCounterQueryTypeNodes:
            return data.nodes;
        case OAGGraphCounterQueryTypeTransactions:
            return data.transactions;
        case OAGGraphCounterQueryTypeUpdates:
            return data.updates;
        case OAGGraphCounterQueryTypeChanges:
            return data.changes;
        case OAGGraphCounterQueryTypeContextID:
            return context.get_id();
        case OAGGraphCounterQueryTypeGraphID:
            return data.id;
        case OAGGraphCounterQueryTypeContextThreadUpdating:
            return context.thread_is_updating();
        case OAGGraphCounterQueryTypeThreadUpdating:
            return data.thread_is_updating();
        case OAGGraphCounterQueryTypeContextNeedsUpdate:
            return context.needs_update();
        case OAGGraphCounterQueryTypeNeedsUpdate:
            return data.needsUpdateAt == data.transactions + 1;
        case OAGGraphCounterQueryTypeMainThreadUpdates:
            return data.mainThreadUpdates;
        case OAGGraphCounterQueryTypeCreatedNodes:
            return data.createdNodes;
        case OAGGraphCounterQueryTypeSubgraphs:
            return data.subgraphs;
        case OAGGraphCounterQueryTypeCreatedSubgraphs:
            return data.createdSubgraphs;
        default:
            return 0;
    }
}

void OAGGraphSetUpdate(const void * _Nullable value) {
    pthread_setspecific(OAG::Graph::current_key(), value);
}

const void * _Nullable OAGGraphClearUpdate(void) {
    void * value = pthread_getspecific(OAG::Graph::current_key());
    const bool isHidden = (uint64_t)value & 0x1;
    if (value != nullptr && !isHidden) {
        pthread_setspecific(OAG::Graph::current_key(), (void *)((uint64_t)value | 0x1));
    }
    return value;
}

// The graph may have been invalidated since withDeadline set the deadline it now restores.
void OAGGraphSetDeadline(OAGGraphRef graph, uint64_t deadline) {
    graph->context.get_graph().deadline = deadline;
    if (!graph->context.isInvalid()) OAG::trace::emit(&graph->context.get_graph(), &OAGTrace::set_deadline);
}

uint64_t OAGGraphGetDeadline(OAGGraphRef graph) {
    if (graph->context.isInvalid()) {
        OAG::precondition_failure("invalidated graph");
    }
    return graph->context.get_graph().deadline;
}

bool OAGGraphHasDeadlinePassed(void) {
    const OAG::Graph *graph = OAG::Graph::updating_graph();
    return graph != nullptr && graph->deadline_passed();
}

void OAGGraphWithoutUpdate(void (*body)(const void *context OAG_SWIFT_CONTEXT) OAG_SWIFT_CC(swift), const void *context) {
    const void *update = OAGGraphClearUpdate();
    body(context);
    OAGGraphSetUpdate(update);
}

void OAGGraphSetNeedsUpdate(OAGGraphRef graph) {
    if (graph->context.isInvalid()) {
        OAG::precondition_failure("invalidated graph");
    }
    graph->context.set_needs_update();
    OAG::trace::emit_graph(&graph->context.get_graph(), &OAGTrace::needs_update);
}

// GUESS: a subgraph invalidated while deferring is detached at once, and its attributes are destroyed at the end.
// The hold is that of a running rule, so it delays the destructions of other graphs too.
bool OAGGraphBeginDeferringSubgraphInvalidation(OAGGraphRef graph) {
    if (graph->context.isInvalid()) {
        OAG::precondition_failure("invalidated graph");
    }
    const bool was_deferring = graph->context.get_graph().subgraphInvalidationDeferrals++ != 0;
    OAGAttributesBeginUse();
    return was_deferring;
}

// Deferrals of several threads overlap, so each end releases one hold, whichever began first.
// The graph may have been invalidated since the matching begin.
void OAGGraphEndDeferringSubgraphInvalidation(OAGGraphRef graph, bool was_deferring) {
    auto &deferrals = graph->context.get_graph().subgraphInvalidationDeferrals;
    uint32_t count = deferrals.load();
    while (count != 0 && !deferrals.compare_exchange_weak(count, count - 1)) {}
    if (count != 0) OAGAttributesEndUse(OAGAttributeNil);
}

#if OAG_TARGET_OS_DARWIN
malloc_zone_t *OAGGraphExternalMallocZone(void) {
    return malloc_default_zone();
}

malloc_zone_t *OAGGraphVMRegionMallocZone(void) {
    return malloc_default_zone();
}

malloc_zone_t *OAGMallocZoneGetCurrentSwiftMetadata(void) {
    return malloc_default_zone();
}
#endif
