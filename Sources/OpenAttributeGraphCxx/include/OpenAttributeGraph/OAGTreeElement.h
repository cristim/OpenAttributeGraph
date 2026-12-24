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

// The iterators remember what they returned last, so records may come and go while one is in use.
typedef struct {
    OAGTreeElement _Nullable element;
    uintptr_t last;
} OAGTreeElementChildIterator OAG_SWIFT_NAME(TreeElementChildIterator);

typedef struct {
    OAGTreeElement _Nullable element;
    uintptr_t last;
} OAGTreeElementNodeIterator OAG_SWIFT_NAME(TreeElementNodeIterator);

typedef struct {
    OAGTreeElement _Nullable element;
    uintptr_t last;
} OAGTreeElementValueIterator OAG_SWIFT_NAME(TreeElementValueIterator);

OAG_EXTERN_C_BEGIN

OAG_EXPORT
OAG_REFINED_FOR_SWIFT
OAGAttribute OAGTreeElementGetValue(OAGTreeElement element) OAG_SWIFT_NAME(getter:OAGTreeElement._value(self:));

OAG_EXPORT
OAG_REFINED_FOR_SWIFT
_Nullable OAGTypeID OAGTreeElementGetType(OAGTreeElement element) OAG_SWIFT_NAME(getter:OAGTreeElement.type(self:));

OAG_EXPORT
OAG_REFINED_FOR_SWIFT
uint32_t OAGTreeElementGetFlags(OAGTreeElement element) OAG_SWIFT_NAME(getter:OAGTreeElement.flags(self:));

OAG_EXPORT
OAG_REFINED_FOR_SWIFT
_Nullable OAGTreeElement OAGTreeElementGetParent(OAGTreeElement element) OAG_SWIFT_NAME(getter:OAGTreeElement.parent(self:));

OAG_EXPORT
OAG_REFINED_FOR_SWIFT
OAGTreeElementChildIterator OAGTreeElementMakeChildIterator(OAGTreeElement element) OAG_SWIFT_NAME(getter:OAGTreeElement.children(self:));

OAG_EXPORT
OAG_REFINED_FOR_SWIFT
_Nullable OAGTreeElement OAGTreeElementGetNextChild(OAGTreeElementChildIterator *iterator) OAG_SWIFT_NAME(OAGTreeElementChildIterator.next(self:));

// GUESS: the next child recorded in the same subgraph as the element, which is what "local" children are here.
OAG_EXPORT
OAG_REFINED_FOR_SWIFT
_Nullable OAGTreeElement OAGTreeElementGetNextChild2(OAGTreeElementChildIterator *iterator) OAG_SWIFT_NAME(OAGTreeElementChildIterator._nextLocal(self:));

OAG_EXPORT
OAG_REFINED_FOR_SWIFT
OAGTreeElementNodeIterator OAGTreeElementMakeNodeIterator(OAGTreeElement element) OAG_SWIFT_NAME(getter:OAGTreeElement.nodes(self:));

// OAGAttributeNil at the end.
OAG_EXPORT
OAG_REFINED_FOR_SWIFT
OAGAttribute OAGTreeElementGetNextNode(OAGTreeElementNodeIterator *iterator) OAG_SWIFT_NAME(OAGTreeElementNodeIterator._next(self:));

OAG_EXPORT
OAG_REFINED_FOR_SWIFT
OAGTreeElementValueIterator OAGTreeElementMakeValueIterator(OAGTreeElement element) OAG_SWIFT_NAME(getter:OAGTreeElement.values(self:));

OAG_EXPORT
OAG_REFINED_FOR_SWIFT
_Nullable OAGTreeValue OAGTreeElementGetNextValue(OAGTreeElementValueIterator *iterator) OAG_SWIFT_NAME(OAGTreeElementValueIterator.next(self:));

OAG_EXPORT
OAG_REFINED_FOR_SWIFT
_Nullable OAGTypeID OAGTreeValueGetType(OAGTreeValue value) OAG_SWIFT_NAME(getter:OAGTreeValue.type(self:));

OAG_EXPORT
OAG_REFINED_FOR_SWIFT
OAGAttribute OAGTreeValueGetValue(OAGTreeValue value) OAG_SWIFT_NAME(getter:OAGTreeValue.value(self:));

// Lives as long as the record.
OAG_EXPORT
OAG_REFINED_FOR_SWIFT
const char * _Nullable OAGTreeValueGetKey(OAGTreeValue value) OAG_SWIFT_NAME(getter:OAGTreeValue.key(self:));

OAG_EXPORT
OAG_REFINED_FOR_SWIFT
uint32_t OAGTreeValueGetFlags(OAGTreeValue value) OAG_SWIFT_NAME(getter:OAGTreeValue.flags(self:));

OAG_EXTERN_C_END

OAG_IMPLICIT_BRIDGING_DISABLED

OAG_ASSUME_NONNULL_END

#endif /* OAGTreeElement_h */
