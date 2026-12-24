//
//  OAGGraphTracing.mm
//  OpenAttributeGraphCxx

#include <OpenAttributeGraph/OAGGraphTracing.h>
#include <OpenAttributeGraphCxx/Graph/Graph.hpp>
#include <OpenAttributeGraphCxx/Misc/assert.hpp>
#include "Trace.hpp"
#include "../Attribute/AttributeSnapshot.hpp"

// Implemented with the attributes (OAGAttribute.cpp).
bool OAGAttributeExists(OAGAttribute attribute);
#include <algorithm>
#include <deque>
#include <mutex>
#include <string>

namespace {
std::mutex traceLock;
std::vector<OAG::trace::Registration> registered;
// Never shrinks, so that the strings stay where they are.
std::deque<std::pair<std::string, std::string>> namedEvents;

const OAG::Graph *traced_graph(OAGGraphRef graph) {
    return graph->context.isInvalid() ? nullptr : &graph->context.get_graph();
}

// Removes the matching registrations and tells each of them that it ended, first with destroy_graph if the graph goes
// away. That call may remove its own trace, or invalidate the graph again, which does not repeat the call.
template <class Predicate> void remove_traces(Predicate matches, bool graphDestroyed = false) {
    std::vector<OAGUniqueID> ids;
    {
        const std::lock_guard<std::mutex> lock(traceLock);
        for (const OAG::trace::Registration &entry : registered) {
            if (matches(entry)) ids.push_back(entry.id);
        }
    }
    const auto take = [](OAGUniqueID id, bool remove) {
        const std::lock_guard<std::mutex> lock(traceLock);
        std::vector<OAG::trace::Registration> taken;
        const auto it = std::find_if(registered.begin(), registered.end(),
                                     [id](const OAG::trace::Registration &entry) { return entry.id == id; });
        if (it == registered.end() || (!remove && it->destroying)) return taken;
        it->destroying = true;
        taken.push_back(*it);
        if (remove) {
            registered.erase(it);
            --OAG::trace::registrations;
        }
        return taken;
    };
    // One at a time: a call may remove the next one, which then has to be told before its context goes.
    for (const OAGUniqueID id : ids) {
        if (graphDestroyed) {
            OAG::trace::deliver_to(take(id, false), [](const OAG::trace::Registration &entry) {
                if (entry.trace.destroy_graph != nullptr) entry.trace.destroy_graph(entry.context, entry.ref);
            }, OAG::trace::Delivery::lifecycle);
        }
        OAG::trace::deliver_to(take(id, true), [](const OAG::trace::Registration &entry) {
            if (entry.trace.end_trace != nullptr) entry.trace.end_trace(entry.context, entry.ref);
        }, OAG::trace::Delivery::end);
    }
}

OAGUniqueID add_trace(OAGGraphRef graph, const OAGTrace *trace, void *context, bool set) {
    if (graph->context.isInvalid()) {
        OAG::precondition_failure("invalidated graph");
    }
    const OAG::trace::Registration entry{OAGMakeUniqueID(), &graph->context.get_graph(), graph, *trace, context, set};
    {
        const std::lock_guard<std::mutex> lock(traceLock);
        registered.push_back(entry);
        ++OAG::trace::registrations;
    }
    OAG::trace::deliver_to({entry}, [](const OAG::trace::Registration &added) {
        if (added.trace.begin_trace != nullptr) added.trace.begin_trace(added.context, added.ref);
    }, OAG::trace::Delivery::lifecycle);
    return entry.id;
}

thread_local bool replaying = false;

bool exists(OAGAttribute attribute) {
    return attribute == OAGAttributeNil || OAGAttributeExists(attribute);
}

// Like emit, but also inside a callback: begin_trace may ask for the replay. An earlier call may have destroyed the
// attribute or the input the call is about.
template <class... Parameters, class... Arguments>
void replay(const OAG::Graph *graph, OAGAttribute attribute, OAGAttribute input,
            void (*OAGTrace::*callback)(void *, Parameters...), Arguments... arguments) {
    OAG::trace::deliver_to(OAG::trace::traces_of(graph), [&](const OAG::trace::Registration &entry) {
        auto function = entry.trace.*callback;
        if (function && exists(attribute) && exists(input)) function(entry.context, arguments...);
    }, OAG::trace::Delivery::lifecycle);
}

const std::pair<std::string, std::string> *named_event(uint32_t event_id) {
    const std::lock_guard<std::mutex> lock(traceLock);
    return event_id != 0 && event_id <= namedEvents.size() ? &namedEvents[event_id - 1] : nullptr;
}
}

namespace OAG {
namespace trace {
std::atomic<uint32_t> registrations{0};
thread_local bool delivering = false;

std::vector<Registration> traces_of(const Graph *graph) {
    const std::lock_guard<std::mutex> lock(traceLock);
    std::vector<Registration> result;
    for (const Registration &entry : registered) {
        if (graph == nullptr || entry.graph == graph) result.push_back(entry);
    }
    return result;
}

bool is_registered(OAGUniqueID id) {
    const std::lock_guard<std::mutex> lock(traceLock);
    return std::any_of(registered.begin(), registered.end(), [id](const Registration &entry) { return entry.id == id; });
}

void context_destroyed(OAGGraphRef ref) {
    if (!active()) return;
    remove_traces([ref](const Registration &entry) { return entry.ref == ref; }, true);
    // What an end_trace added to the graph that goes away gets no call.
    const std::lock_guard<std::mutex> lock(traceLock);
    const auto dead = std::remove_if(registered.begin(), registered.end(),
                                     [ref](const Registration &entry) { return entry.ref == ref; });
    registrations -= static_cast<uint32_t>(registered.end() - dead);
    registered.erase(dead, registered.end());
}
} /* trace */

void Graph::trace_assertion_failure(bool remove, const char *format, ...) OAG_NOEXCEPT {
    // TODO
}
} /* OAG */

void OAGGraphStartTracing(_Nullable OAGGraphRef graph, OAGGraphTraceOptions options) {
    OAGGraphStartTracing2(graph, options, NULL);
}

void OAGGraphStartTracing2(_Nullable OAGGraphRef graph, OAGGraphTraceOptions options, _Nullable CFArrayRef array) {
    // TODO
}

void OAGGraphStopTracing(_Nullable OAGGraphRef graph) {
    // TODO
}

OAGUniqueID OAGGraphAddTrace(OAGGraphRef graph, const OAGTrace *trace, void *context) {
    return add_trace(graph, trace, context, false);
}

void OAGGraphRemoveTrace(OAGGraphRef graph, OAGUniqueID trace_id) {
    remove_traces([trace_id](const OAG::trace::Registration &entry) { return entry.id == trace_id; });
}

void OAGGraphSetTrace(OAGGraphRef graph, const OAGTrace *trace, void *context) {
    remove_traces([graph](const OAG::trace::Registration &entry) { return entry.set && entry.ref == graph; });
    if (trace != nullptr) add_trace(graph, trace, context, true);
}

void OAGGraphResetTrace(OAGGraphRef graph) {
    OAGGraphSetTrace(graph, nullptr, nullptr);
}

void OAGGraphPrepareTrace(OAGGraphRef graph) {
    // A callback of the replay that asked for another one would never end.
    if (!OAG::trace::active() || replaying) return;
    const OAG::Graph *data = traced_graph(graph);
    if (data == nullptr) return;
    replaying = true;
    OAG::trace::replay_subgraphs(data);
    const auto attributes = OAG::attribute_snapshots(data, 0);
    for (const auto &attribute : attributes) {
        replay(data, attribute.id, OAGAttributeNil,
               attribute.indirect ? &OAGTrace::added_indirect_attribute : &OAGTrace::added_attribute, attribute.id);
    }
    for (const auto &attribute : attributes) {
        for (OAGAttribute input : attribute.inputs) {
            replay(data, attribute.id, input, &OAGTrace::add_edge, attribute.id, input, 0u);
        }
    }
    replaying = false;
}

void OAGGraphSyncTracing(OAGGraphRef graph) {}

bool OAGGraphIsTracingActive(OAGGraphRef graph) {
    if (!OAG::trace::active()) return false;
    const OAG::Graph *data = traced_graph(graph);
    return data != nullptr && !OAG::trace::traces_of(data).empty();
}

CFStringRef OAGGraphCopyTracePath(OAGGraphRef graph) {
    return nullptr;
}

bool OAGGraphTraceEventEnabled(void) {
    bool enabled = false;
    if (OAG::trace::active()) {
        OAG::trace::deliver(nullptr, [&enabled](const OAG::trace::Registration &entry) {
            enabled = enabled || (entry.trace.named_event != nullptr &&
                (entry.trace.named_event_enabled == nullptr || entry.trace.named_event_enabled(entry.context)));
        });
    }
    return enabled;
}

void OAGGraphAddTraceEvent(OAGGraphRef graph, const char *name, const void *value, OAGTypeID type) {
    if (!OAG::trace::active()) return;
    if (const OAG::Graph *data = traced_graph(graph)) {
        OAG::trace::emit_graph(data, &OAGTrace::custom_event, name, value, type);
    }
}

void OAGGraphAddNamedTraceEvent(OAGGraphRef graph, uint32_t event_id, uint32_t arg_count, const void *args,
                                CFDataRef data, uint32_t arg6) {
    if (!OAG::trace::active()) return;
    const OAG::Graph *traced = traced_graph(graph);
    if (traced == nullptr) return;
    OAG::trace::deliver(traced, [&](const OAG::trace::Registration &entry) {
        if (entry.trace.named_event == nullptr) return;
        if (entry.trace.named_event_enabled != nullptr && !entry.trace.named_event_enabled(entry.context)) return;
        entry.trace.named_event(entry.context, entry.ref, event_id, arg_count, args, data, arg6);
    });
}

uint32_t OAGGraphRegisterNamedTraceEvent(const char *name, const char *subsystem) {
    const std::pair<std::string, std::string> event{name, subsystem != nullptr ? subsystem : ""};
    const std::lock_guard<std::mutex> lock(traceLock);
    for (size_t index = 0; index < namedEvents.size(); ++index) {
        if (namedEvents[index] == event) return static_cast<uint32_t>(index + 1);
    }
    namedEvents.push_back(event);
    return static_cast<uint32_t>(namedEvents.size());
}

const char *OAGGraphGetTraceEventName(uint32_t event_id) {
    const auto *event = named_event(event_id);
    return event != nullptr ? event->first.c_str() : nullptr;
}

const char *OAGGraphGetTraceEventSubsystem(uint32_t event_id) {
    const auto *event = named_event(event_id);
    return event != nullptr && !event->second.empty() ? event->second.c_str() : nullptr;
}
