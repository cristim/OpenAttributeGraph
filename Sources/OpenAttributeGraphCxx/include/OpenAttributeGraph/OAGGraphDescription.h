//
//  OAGGraphDescription.h
//  OpenAttributeGraphCxx

#ifndef OAGGraphDescription_h
#define OAGGraphDescription_h

#include <OpenAttributeGraph/OAGBase.h>
#include <OpenAttributeGraph/OAGGraph.h>

OAG_ASSUME_NONNULL_BEGIN

OAG_IMPLICIT_BRIDGING_ENABLED

OAG_EXTERN_C_BEGIN

#if OAG_OBJC_FOUNDATION

typedef CFStringRef OAGDescriptionOption OAG_SWIFT_STRUCT OAG_SWIFT_NAME(DescriptionOption);

OAG_EXPORT
const OAGDescriptionOption OAGDescriptionFormat OAG_SWIFT_NAME(DescriptionOption.format);

OAG_EXPORT
const OAGDescriptionOption OAGDescriptionIncludeValues OAG_SWIFT_NAME(DescriptionOption.includeValues);

OAG_EXPORT
const OAGDescriptionOption OAGDescriptionTruncationLimit OAG_SWIFT_NAME(DescriptionOption.truncationLimit);

OAG_EXPORT
const OAGDescriptionOption OAGDescriptionMaxFrames OAG_SWIFT_NAME(DescriptionOption.maxFrames);

static const CFStringRef OAGDescriptionFormatDot OAG_SWIFT_NAME(OAGGraphRef.descriptionFormatDot) = CFSTR("graph/dot");

static const CFStringRef OAGDescriptionFormatDictionary OAG_SWIFT_NAME(OAGGraphRef.descriptionFormatDictionary) = CFSTR("graph/dict");

static const CFStringRef OAGDescriptionAllGraphs OAG_SWIFT_NAME(OAGGraphRef.descriptionAllGraphs) = CFSTR("all_graphs");

#endif

OAG_EXPORT
OAG_REFINED_FOR_SWIFT
void OAGGraphArchiveJSON(char const * _Nullable name) OAG_SWIFT_NAME(OAGGraphRef.archiveJSON(name:));

OAG_EXPORT
OAG_REFINED_FOR_SWIFT
void OAGGraphArchiveJSON2(char const * _Nullable name, bool exclude_values) OAG_SWIFT_NAME(OAGGraphRef.archiveJSON(name:excludeValues:));

// The descriptions below are allocated with malloc; the caller frees them.
// Apple exports none of these, so they stay inside the library.
#define OAG_HIDDEN __attribute__((__visibility__("hidden")))

// The attributes of `graph` as a DOT digraph. Zero cuts values after the default number of bytes.
OAG_HIDDEN
OAG_REFINED_FOR_SWIFT
char *OAGGraphCopyDotDescription(OAGGraphRef graph, bool include_values, size_t truncation_limit);

// The same for `graph`, or all graphs for null, as JSON.
OAG_HIDDEN
OAG_REFINED_FOR_SWIFT
char *OAGGraphCopyJSONDescription(OAGGraphRef _Nullable graph, bool include_values, size_t truncation_limit);

// The rules being evaluated on this thread, a line each, the innermost first and at most `max_frames` of them.
OAG_HIDDEN
OAG_REFINED_FOR_SWIFT
char *OAGGraphCopyStackDescription(long max_frames);

// The rule being evaluated on this thread, `index` rules out from the innermost, and its inputs, as JSON. Null beyond the
// outermost one.
OAG_HIDDEN
OAG_REFINED_FOR_SWIFT
char *_Nullable OAGGraphCopyFrameDescription(size_t index);

OAG_EXPORT
OAG_REFINED_FOR_SWIFT
_Nullable CFTypeRef OAGGraphDescription(_Nullable OAGGraphRef graph, CFDictionaryRef options) OAG_SWIFT_NAME(OAGGraphRef.description(_:options:));

OAG_EXTERN_C_END

OAG_IMPLICIT_BRIDGING_DISABLED

OAG_ASSUME_NONNULL_END

#endif /* OAGGraphDescription_h */
