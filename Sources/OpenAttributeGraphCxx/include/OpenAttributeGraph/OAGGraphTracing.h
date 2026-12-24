//
//  OAGGraphTracing.h
//  OpenAttributeGraphCxx

#ifndef OAGGraphTracing_hpp
#define OAGGraphTracing_hpp

#include <OpenAttributeGraph/OAGBase.h>
#include <OpenAttributeGraph/OAGGraph.h>
#include <OpenAttributeGraph/OAGTypeID.h>
#include <OpenAttributeGraph/OAGUniqueID.h>

typedef OAG_OPTIONS(uint32_t, OAGGraphTraceOptions) {
    OAGGraphTraceOptionsEnabled = 1 << 0,
    OAGGraphTraceOptionsFull = 1 << 1,
    OAGGraphTraceOptionsBacktrace = 1 << 2,
    OAGGraphTraceOptionsPrepare = 1 << 3,
    OAGGraphTraceOptionsCustom = 1 << 4,
    OAGGraphTraceOptionsAll = 1 << 5,
} OAG_SWIFT_NAME(OAGGraphRef.TraceOptions);

typedef struct OAGTrace *OAGTraceRef;

OAG_ASSUME_NONNULL_BEGIN

OAG_IMPLICIT_BRIDGING_ENABLED

OAG_EXTERN_C_BEGIN

// Open gap: no trace is written to a file. OAGGraphStartTracing, OAGGraphStartTracing2, OAGGraphStopTracing and
// OAGGraphSyncTracing do nothing, and OAGGraphCopyTracePath returns null.

OAG_EXPORT
OAG_REFINED_FOR_SWIFT
void OAGGraphStartTracing(_Nullable OAGGraphRef graph, OAGGraphTraceOptions options) OAG_SWIFT_NAME(OAGGraphRef.startTracing(_:options:));

OAG_EXPORT
OAG_REFINED_FOR_SWIFT
void OAGGraphStartTracing2(_Nullable OAGGraphRef graph, OAGGraphTraceOptions options, _Nullable CFArrayRef subsystems) OAG_SWIFT_NAME(OAGGraphRef.startTracing(_:flags:subsystems:));

OAG_EXPORT
OAG_REFINED_FOR_SWIFT
void OAGGraphStopTracing(_Nullable OAGGraphRef graph) OAG_SWIFT_NAME(OAGGraphRef.stopTracing(_:));

OAG_EXPORT
OAG_REFINED_FOR_SWIFT
OAGUniqueID OAGGraphAddTrace(OAGGraphRef graph, const struct OAGTrace *trace, void *_Nullable context)
OAG_SWIFT_NAME(OAGGraphRef.addTrace(self:_:context:));

OAG_EXPORT
OAG_REFINED_FOR_SWIFT
void OAGGraphRemoveTrace(OAGGraphRef graph, OAGUniqueID trace_id) OAG_SWIFT_NAME(OAGGraphRef.removeTrace(self:traceID:));

// A trace is a copy of an OAGTrace (OAGTrace.h), whose `events` is not looked at. Its callbacks run on the thread that
// causes the event, without any lock of the graph, and what a callback itself causes is not traced. One that gets a graph
// gets the one the trace was added to; it and a subgraph may be going away, so neither may be retained there.
// begin_trace, destroy_graph and end_trace arrive also for what a callback causes. After a removal returns, the removing
// thread makes no more calls; removal does not wait for other threads, so a callback may still be running or about to
// run on one, and the context has to outlive that.

// GUESS: the signature. Replaces the trace set with this call, leaving those of OAGGraphAddTrace; null only removes it.
OAG_EXPORT
OAG_REFINED_FOR_SWIFT
void OAGGraphSetTrace(OAGGraphRef graph, const struct OAGTrace *_Nullable trace, void *_Nullable context);

// GUESS: removes the trace of OAGGraphSetTrace.
OAG_EXPORT
OAG_REFINED_FOR_SWIFT
void OAGGraphResetTrace(OAGGraphRef graph);

// GUESS: the signature and meaning. The graph's traces are told of the subgraphs, attributes and edges there already,
// through the callbacks of their creation. It does nothing inside one of the calls it makes itself.
OAG_EXPORT
OAG_REFINED_FOR_SWIFT
void OAGGraphPrepareTrace(OAGGraphRef graph);

OAG_EXPORT
OAG_REFINED_FOR_SWIFT
void OAGGraphSyncTracing(OAGGraphRef graph);

OAG_EXPORT
OAG_REFINED_FOR_SWIFT
bool OAGGraphIsTracingActive(OAGGraphRef graph);

// GUESS: the signature.
OAG_EXPORT
OAG_REFINED_FOR_SWIFT
CFStringRef _Nullable OAGGraphCopyTracePath(OAGGraphRef _Nullable graph);

// GUESS: the signature. True if a trace would take a named event. It takes no argument so that whatever a caller
// passes is harmless.
OAG_EXPORT
OAG_REFINED_FOR_SWIFT
bool OAGGraphTraceEventEnabled(void);

// GUESS: the signature, after the `custom_event` callback. `name`, `value` and `type` are only handed on.
OAG_EXPORT
OAG_REFINED_FOR_SWIFT
void OAGGraphAddTraceEvent(OAGGraphRef graph, const char *name, const void *value, OAGTypeID type);

// GUESS: the signature, after the `named_event` callback. The arguments after `graph` are only handed on.
OAG_EXPORT
OAG_REFINED_FOR_SWIFT
void OAGGraphAddNamedTraceEvent(OAGGraphRef graph, uint32_t event_id, uint32_t arg_count, const void *_Nullable args,
                                CFDataRef _Nullable data, uint32_t arg6);

// GUESS: the signature. The same name and subsystem give the same identifier, which is never zero.
OAG_EXPORT
OAG_REFINED_FOR_SWIFT
uint32_t OAGGraphRegisterNamedTraceEvent(const char *name, const char *_Nullable subsystem);

// Null for an identifier that was not registered. The strings live as long as the process.
OAG_EXPORT
OAG_REFINED_FOR_SWIFT
const char *_Nullable OAGGraphGetTraceEventName(uint32_t event_id);

OAG_EXPORT
OAG_REFINED_FOR_SWIFT
const char *_Nullable OAGGraphGetTraceEventSubsystem(uint32_t event_id);

OAG_EXTERN_C_END

OAG_IMPLICIT_BRIDGING_DISABLED

OAG_ASSUME_NONNULL_END

#endif /* OAGGraphTracing_hpp */
