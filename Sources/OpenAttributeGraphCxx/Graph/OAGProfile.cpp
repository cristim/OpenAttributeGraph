//
//  OAGProfile.cpp
//  OpenAttributeGraphCxx

#include <OpenAttributeGraph/OAGGraph.h>
#include <OpenAttributeGraphCxx/Graph/Graph.hpp>
#include <OpenAttributeGraphCxx/Misc/assert.hpp>
#include "../Attribute/AttributeSnapshot.hpp"
#include "Profile.hpp"
#include "Trace.hpp"
#include <atomic>
#include <chrono>
#include <map>
#include <mutex>
#include <set>

namespace {
using Clock = std::chrono::steady_clock;

struct Total {
    uint64_t count = 0;
    uint64_t nanoseconds = 0;

    void add(Clock::time_point start, Clock::time_point end) {
        ++count;
        nanoseconds += std::chrono::duration_cast<std::chrono::nanoseconds>(end - start).count();
    }
};

struct OpenEvent {
    OAGAttribute attribute;
    std::string name;
    const OAG::Graph *graph;
    Clock::time_point start;
};

std::mutex profileLock;
// Whether any graph is profiled, so that the calls cost next to nothing otherwise.
std::atomic<bool> profiling{false};
bool profilingAll = false;
std::set<const OAG::Graph *> profiled;
std::map<std::pair<const OAG::Graph *, std::string>, Total> events;
std::map<std::string, Total> marks;
// A mark's time is what passed since the one before it, or since profiling started.
Clock::time_point lastMark;
thread_local std::vector<OpenEvent> openEvents;
// GUESS: more than are ever nested. The oldest goes first, as its end may never come.
constexpr size_t open_event_limit = 256;

bool enabled_locked(const OAG::Graph *graph) {
    return profilingAll || profiled.count(graph) != 0;
}

void start_locked() {
    if (!profilingAll && profiled.empty()) lastMark = Clock::now();
}

const OAG::Graph *graph_of(OAGAttribute attribute) {
    const OAG::Graph *graph = OAG::attribute_graph(attribute);
    return graph != nullptr ? graph : OAG::Graph::updating_graph();
}
}

void OAG::Graph::all_start_profiling(uint32_t) OAG_NOEXCEPT {
    const std::lock_guard<std::mutex> lock(profileLock);
    start_locked();
    profilingAll = true;
    profiling = true;
}

// GUESS: stopping all also stops the graphs that were started one by one.
void OAG::Graph::all_stop_profiling() OAG_NOEXCEPT {
    const std::lock_guard<std::mutex> lock(profileLock);
    profilingAll = false;
    profiled.clear();
    profiling = false;
}

void OAG::Graph::start_profiling(uint32_t) OAG_NOEXCEPT {
    const std::lock_guard<std::mutex> lock(profileLock);
    start_locked();
    profiled.insert(this);
    profiling = true;
}

void OAG::Graph::stop_profiling() OAG_NOEXCEPT {
    const std::lock_guard<std::mutex> lock(profileLock);
    profiled.erase(this);
    profiling = profilingAll || !profiled.empty();
}

std::vector<OAG::ProfileEntry> OAG::profile_entries(const Graph *graph) {
    const std::lock_guard<std::mutex> lock(profileLock);
    std::vector<ProfileEntry> result;
    std::map<std::string, Total> named;
    for (const auto &[key, total] : events) {
        if (graph != nullptr && key.first != graph) continue;
        named[key.second].count += total.count;
        named[key.second].nanoseconds += total.nanoseconds;
    }
    for (const auto &[name, total] : named) result.push_back({false, name, total.count, total.nanoseconds});
    for (const auto &[name, total] : marks) result.push_back({true, name, total.count, total.nanoseconds});
    return result;
}

// The marks go only with all the graphs.
void OAGGraphResetProfile(_Nullable OAGGraphRef graph) {
    if (graph != nullptr && graph->context.isInvalid()) {
        OAG::precondition_failure("invalidated graph");
    }
    const std::lock_guard<std::mutex> lock(profileLock);
    if (graph == nullptr) {
        events.clear();
        marks.clear();
        lastMark = Clock::now();
        return;
    }
    const OAG::Graph *data = &graph->context.get_graph();
    for (auto it = events.begin(); it != events.end();) {
        it = it->first.first == data ? events.erase(it) : std::next(it);
    }
}

bool OAGGraphIsProfilingEnabled(OAGGraphRef graph) {
    const OAG::Graph *data = graph != nullptr && !graph->context.isInvalid() ? &graph->context.get_graph() : nullptr;
    const std::lock_guard<std::mutex> lock(profileLock);
    return enabled_locked(data);
}

void OAGGraphBeginProfileEvent(OAGAttribute attribute, const char *name) {
    if (!profiling && !OAG::trace::active()) return;
    const OAG::Graph *graph = graph_of(attribute);
    if (graph == nullptr) return;
    OAG::trace::emit(graph, &OAGTrace::begin_event, attribute, name);
    {
        const std::lock_guard<std::mutex> lock(profileLock);
        if (!enabled_locked(graph)) return;
    }
    if (openEvents.size() >= open_event_limit) openEvents.erase(openEvents.begin());
    openEvents.push_back({attribute, name, graph, Clock::now()});
}

void OAGGraphEndProfileEvent(OAGAttribute attribute, const char *name) {
    // Also when off: an event begun before has to be closed, or a later end would take it.
    if (!profiling && openEvents.empty() && !OAG::trace::active()) return;
    const Clock::time_point end = Clock::now();
    if (const OAG::Graph *graph = graph_of(attribute)) {
        OAG::trace::emit(graph, &OAGTrace::end_event, attribute, name);
    }
    for (auto it = openEvents.rbegin(); it != openEvents.rend(); ++it) {
        if (it->attribute != attribute || it->name != name) continue;
        {
            const std::lock_guard<std::mutex> lock(profileLock);
            if (enabled_locked(it->graph)) events[{it->graph, it->name}].add(it->start, end);
        }
        openEvents.erase(std::next(it).base());
        return;
    }
}

void OAGGraphMarkProfile(const char *name) {
    OAG::trace::emit(nullptr, &OAGTrace::mark_profile, name);
    if (!profiling) return;
    const std::lock_guard<std::mutex> lock(profileLock);
    const Clock::time_point now = Clock::now();
    marks[name].add(lastMark, now);
    lastMark = now;
}
