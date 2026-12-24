//
//  Trace.hpp
//  OpenAttributeGraphCxx

#ifndef Trace_hpp
#define Trace_hpp

#include <OpenAttributeGraph/OAGGraphTracing.h>
#include <OpenAttributeGraph/OAGTrace.h>
#include <OpenAttributeGraphCxx/Graph/Graph.hpp>
#include <atomic>
#include <vector>

namespace OAG {
namespace trace {
struct Registration {
    OAGUniqueID id;
    const Graph *graph;
    // Removed before the graph object goes away.
    OAGGraphRef ref;
    OAGTrace trace;
    void *context;
    // Added with OAGGraphSetTrace.
    bool set;
    // Its graph goes away: destroy_graph was called.
    bool destroying = false;
};

extern std::atomic<uint32_t> registrations;
// A callback of this thread is running.
extern thread_local bool delivering;

inline bool active() {
    return registrations.load(std::memory_order_relaxed) != 0;
}

// The traces of `graph`, or all of them for null.
std::vector<Registration> traces_of(const Graph *graph);
// Tells the traces of the graph of its subgraphs and their children, as if they were created now.
void replay_subgraphs(const Graph *graph);
// Tells the traces added to this graph object that it goes away, and removes them.
void context_destroyed(OAGGraphRef ref);

// Whether the trace has not been removed since.
bool is_registered(OAGUniqueID id);

enum class Delivery {
    // Dropped inside another callback.
    event,
    // begin_trace and destroy_graph, which arrive there too.
    lifecycle,
    // end_trace, for a trace that is removed already.
    end,
};

// Runs `body` for each trace with the running rule hidden, so that what a callback reads is no input of it. A trace that
// an earlier call removed is skipped. Never called with a lock held.
template <class Body>
void deliver_to(const std::vector<Registration> &traces, Body body, Delivery delivery = Delivery::event) {
    if (traces.empty() || (delivering && delivery == Delivery::event)) return;
    const void *update = OAGGraphClearUpdate();
    const bool outer = delivering;
    delivering = true;
    for (const Registration &entry : traces) {
        if (delivery == Delivery::end || is_registered(entry.id)) body(entry);
    }
    delivering = outer;
    OAGGraphSetUpdate(update);
}

template <class Body> void deliver(const Graph *graph, Body body) {
    if (!delivering) deliver_to(traces_of(graph), body);
}

template <class... Parameters, class... Arguments>
void emit(const Graph *graph, void (*OAGTrace::*callback)(void *, Parameters...), Arguments... arguments) {
    if (!active()) return;
    deliver(graph, [&](const Registration &entry) {
        if (auto function = entry.trace.*callback) function(entry.context, arguments...);
    });
}

// For the callbacks that take the graph first: each trace gets the one it was added to.
template <class... Parameters, class... Arguments>
void emit_graph(const Graph *graph, void (*OAGTrace::*callback)(void *, OAGGraphRef, Parameters...),
                Arguments... arguments) {
    if (!active()) return;
    deliver(graph, [&](const Registration &entry) {
        if (auto function = entry.trace.*callback) function(entry.context, entry.ref, arguments...);
    });
}
} /* trace */
} /* OAG */

#endif /* Trace_hpp */
