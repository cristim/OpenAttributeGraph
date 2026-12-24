//
//  OAGGraphTracing.mm
//  OpenAttributeGraphCxx

#include <OpenAttributeGraph/OAGGraphTracing.h>
#include <OpenAttributeGraphCxx/Graph/Graph.hpp>
#include <deque>
#include <mutex>
#include <string>

namespace {
std::mutex traceLock;
// Never shrinks, so that the strings stay where they are.
std::deque<std::pair<std::string, std::string>> namedEvents;

const std::pair<std::string, std::string> *named_event(uint32_t event_id) {
    const std::lock_guard<std::mutex> lock(traceLock);
    return event_id != 0 && event_id <= namedEvents.size() ? &namedEvents[event_id - 1] : nullptr;
}
}

namespace OAG {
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
