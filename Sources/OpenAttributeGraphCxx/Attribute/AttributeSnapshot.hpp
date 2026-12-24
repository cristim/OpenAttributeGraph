//
//  AttributeSnapshot.hpp
//  OpenAttributeGraphCxx

#ifndef AttributeSnapshot_hpp
#define AttributeSnapshot_hpp

#include <OpenAttributeGraph/OAGAttribute.h>
#include <OpenAttributeGraphCxx/Graph/Graph.hpp>
#include <optional>
#include <string>
#include <vector>

namespace OAG {
// What the descriptions say about an attribute. It holds nothing of the attribute itself.
struct AttributeSnapshot {
    OAGAttribute id;
    const Graph *graph;
    std::string valueType;
    // Empty without a rule.
    std::string bodyType;
    // Only for a value that was asked for and exists.
    std::optional<std::string> value;
    bool dirty;
    // The source of an offset or indirect attribute, else OAGAttributeNil.
    OAGAttribute source;
    bool indirect;
    std::vector<OAGAttribute> inputs;
    // Of the frames of a stack only: the rule's body type, and for each input whether it changed for the rule.
    const void *_Nullable bodyMetadata;
    std::vector<bool> changed;
};

// The attributes of `graph`, or of all graphs for null, in creation order. A nonzero `valueLimit` also describes the
// values, each cut to that many bytes. Takes the attribute lock; describing runs without it.
std::vector<AttributeSnapshot> attribute_snapshots(const Graph *_Nullable graph, size_t valueLimit);

// The attributes being evaluated on this thread, the innermost first.
std::vector<AttributeSnapshot> stack_snapshots();

// The graph of an attribute or of its source; null for an unknown one.
const Graph *_Nullable attribute_graph(OAGAttribute attribute);

// Implemented with the descriptions (GraphDescription.cpp); as the C functions of the same names.
char *_Nullable copy_frame_description(size_t index, const void *_Nullable *_Nullable bodyMetadata);
char *copy_dot_description(const Graph *_Nullable graph, bool includeValues, size_t valueLimit);
char *copy_json_description(const Graph *_Nullable graph, bool includeValues, size_t valueLimit);
} /* OAG */

#endif /* AttributeSnapshot_hpp */
