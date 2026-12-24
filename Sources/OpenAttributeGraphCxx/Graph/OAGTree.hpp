//
//  OAGTree.hpp
//  OpenAttributeGraphCxx
//
//  Copyright (C) 2026 Lubos Dolezel

#ifndef OAGTree_hpp
#define OAGTree_hpp

#include <OpenAttributeGraph/OAGSubgraph.h>
#include <unordered_set>
#include <vector>

// The tree records (OAGTree.cpp). Their lock is a leaf: these may be called with any other lock of the library held,
// except OAGTreeBeginElement and OAGTreeSetOwner, whose subgraph must not be invalidated.
void OAGTreeBeginElement(OAGSubgraphRef subgraph, OAGAttribute value, OAGTypeID type, uint32_t flags);
void OAGTreeAddValue(OAGAttribute value, OAGTypeID type, const char *key, uint32_t flags);
void OAGTreeEndElement(OAGAttribute value);
// A new attribute belongs to the element that is open on this thread.
void OAGTreeAddNode(OAGAttribute attribute);
void OAGTreeSetOwner(OAGSubgraphRef subgraph, OAGAttribute owner);
OAGTreeElement OAGTreeGetRoot(OAGSubgraphRef subgraph);
void OAGTreeForgetSubgraphs(const std::vector<OAGSubgraphRef> &subgraphs);
void OAGTreeForgetAttributes(const std::unordered_set<OAGAttribute> &attributes);

#endif /* OAGTree_hpp */
