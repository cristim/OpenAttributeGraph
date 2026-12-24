//
//  OAGTreeElement.h
//  OpenAttributeGraphCxx
//
//  Copyright (C) 2026 Lubos Dolezel

#ifndef OAGTreeElement_h
#define OAGTreeElement_h

#include <OpenAttributeGraph/OAGBase.h>
#include <OpenAttributeGraph/OAGGraph.h>
#include <OpenAttributeGraph/OAGTypeID.h>

OAG_ASSUME_NONNULL_BEGIN

OAG_IMPLICIT_BRIDGING_ENABLED

// Handles of the tree records that subgraphs keep while recording is on (OAGSubgraphSetShouldRecordTree). A handle
// is a number, never reused and never dereferenced: once its record is gone it reads as an empty one.
typedef const struct OAGTreeElementStorage * OAGTreeElement OAG_SWIFT_STRUCT OAG_SWIFT_NAME(TreeElement);
typedef const struct OAGTreeValueStorage * OAGTreeValue OAG_SWIFT_STRUCT OAG_SWIFT_NAME(TreeValue);

OAG_IMPLICIT_BRIDGING_DISABLED

OAG_ASSUME_NONNULL_END

#endif /* OAGTreeElement_h */
