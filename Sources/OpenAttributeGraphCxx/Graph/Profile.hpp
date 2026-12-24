//
//  Profile.hpp
//  OpenAttributeGraphCxx

#ifndef Profile_hpp
#define Profile_hpp

#include <OpenAttributeGraphCxx/Graph/Graph.hpp>
#include <string>
#include <vector>

namespace OAG {
struct ProfileEntry {
    bool mark;
    std::string name;
    uint64_t count;
    uint64_t nanoseconds;
};

// The events of `graph`, or of all graphs for null, and the marks, which belong to no graph.
std::vector<ProfileEntry> profile_entries(const Graph *_Nullable graph);
} /* OAG */

#endif /* Profile_hpp */
