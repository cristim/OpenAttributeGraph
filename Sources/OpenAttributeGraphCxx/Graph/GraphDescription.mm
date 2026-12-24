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

CFTypeRef OAG::Graph::description(const Graph * _Nullable graph, NSDictionary* dic) {
    NSString *format = dic[(__bridge NSString *)OAGDescriptionFormat];
    const bool includeValues = [dic[(__bridge NSString *)OAGDescriptionIncludeValues] boolValue];
    const size_t limit = [dic[(__bridge NSString *)OAGDescriptionTruncationLimit] unsignedLongValue];
    char *text = nullptr;
    if ([format isEqualToString:@"stack/text"]) {
        // GUESS: this format, which is where maxFrames applies.
        NSNumber *frames = dic[(__bridge NSString *)OAGDescriptionMaxFrames];
        text = OAGGraphCopyStackDescription(frames != nil ? frames.longValue : LONG_MAX);
    } else if ([format isEqualToString:(__bridge NSString *)OAGDescriptionFormatDictionary]) {
        text = copy_json_description(graph, includeValues, limit);
    } else if (graph != nullptr && [format isEqualToString:(__bridge NSString *)OAGDescriptionFormatDot]) {
        text = copy_dot_description(graph, includeValues, limit);
    }
    if (text == nullptr) return NULL;
    id result;
    if ([format isEqualToString:(__bridge NSString *)OAGDescriptionFormatDictionary]) {
        NSData *data = [NSData dataWithBytesNoCopy:text length:strlen(text) freeWhenDone:YES];
        result = [NSJSONSerialization JSONObjectWithData:data options:NSJSONReadingMutableContainers error:nil];
    } else {
        result = [NSString stringWithUTF8String:text];
        free(text);
    }
    return result != nil ? CFAutorelease((__bridge_retained CFTypeRef)result) : NULL;
}

#endif /* OAG_OBJC_FOUNDATION */
