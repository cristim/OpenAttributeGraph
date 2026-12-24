//
//  GraphDescription.mm
//  OpenAttributeGraphCxx

#include <OpenAttributeGraph/OAGGraphDescription.h>
#include <OpenAttributeGraph/OAGGraph.h>
#include <OpenAttributeGraphCxx/Graph/Graph.hpp>
#include <OpenAttributeGraphCxx/Misc/assert.hpp>
#include "../Attribute/AttributeSnapshot.hpp"

#if OAG_OBJC_FOUNDATION

#include <Foundation/Foundation.h>

const CFStringRef OAGDescriptionFormat = CFSTR("format");
const CFStringRef OAGDescriptionIncludeValues = CFSTR("include-values");
// GUESS: the key strings.
const CFStringRef OAGDescriptionTruncationLimit = CFSTR("truncation-limit");
const CFStringRef OAGDescriptionMaxFrames = CFSTR("max-frames");

// Implemented in Swift: the type as an object that casts back to it, retained.
extern "C" void *OAGSwiftCopyTypeObject(const void *type);

CFTypeRef OAGGraphDescription(OAGGraphRef graph, CFDictionaryRef options) {
    if (graph == nullptr) {
        return OAG::Graph::description(nullptr, (__bridge NSDictionary*)options);
    }
    if (graph->context.isInvalid()) {
        OAG::precondition_failure("invalidated graph");
    }
    return OAG::Graph::description(&graph->context.get_graph(), (__bridge NSDictionary*)options);
}

void OAGGraphArchiveJSON(char const * _Nullable name) {
    OAG::Graph::write_to_file(nullptr, name, 0);
}

void OAGGraphArchiveJSON2(char const * _Nullable name, bool exclude_values) {
    OAG::Graph::write_to_file(nullptr, name, exclude_values);
}

CFTypeRef OAG::Graph::description(const Graph * _Nullable graph, NSDictionary* dic) {
    NSString *format = dic[(__bridge NSString *)OAGDescriptionFormat];
    const bool includeValues = [dic[(__bridge NSString *)OAGDescriptionIncludeValues] boolValue];
    const size_t limit = [dic[(__bridge NSString *)OAGDescriptionTruncationLimit] unsignedLongValue];
    // SwiftUI asks for this to say which properties of a view changed. GUESS: the meaning of its entries.
    if ([format isEqualToString:@"stack/frame"]) {
        const void *type = nullptr;
        char *frame = copy_frame_description([dic[@"frame_index"] unsignedLongValue], &type);
        if (frame == nullptr) return NULL;
        NSData *data = [NSData dataWithBytesNoCopy:frame length:strlen(frame) freeWhenDone:YES];
        NSMutableDictionary *dictionary =
            [NSJSONSerialization JSONObjectWithData:data options:NSJSONReadingMutableContainers error:nil];
        if (type != nullptr) dictionary[@"self-type"] = (__bridge ::id)CFAutorelease(OAGSwiftCopyTypeObject(type));
        return dictionary != nil ? CFAutorelease(CFRetain((__bridge CFTypeRef)dictionary)) : NULL;
    }
    char *text = nullptr;
    if ([format isEqualToString:(__bridge NSString *)OAGDescriptionFormatDictionary]) {
        text = copy_json_description(graph, includeValues, limit);
    } else if (graph != nullptr && [format isEqualToString:(__bridge NSString *)OAGDescriptionFormatDot]) {
        text = copy_dot_description(graph, includeValues, limit);
    }
    if (text == nullptr) return NULL;
    ::id result;
    if ([format isEqualToString:(__bridge NSString *)OAGDescriptionFormatDictionary]) {
        NSData *data = [NSData dataWithBytesNoCopy:text length:strlen(text) freeWhenDone:YES];
        NSMutableDictionary *dictionary =
            [NSJSONSerialization JSONObjectWithData:data options:NSJSONReadingMutableContainers error:nil];
        // As the compatibility tests expect: without a graph, the graphs are listed only when all are asked for.
        if (graph == nullptr && ![dic[(__bridge NSString *)OAGDescriptionAllGraphs] boolValue]) {
            dictionary[@"graphs"] = @[];
        }
        result = dictionary;
    } else {
        result = [NSString stringWithUTF8String:text];
        free(text);
    }
    // Right with and without ARC.
    return result != nil ? CFAutorelease(CFRetain((__bridge CFTypeRef)result)) : NULL;
}

#endif /* OAG_OBJC_FOUNDATION */
