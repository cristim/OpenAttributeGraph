//
//  OAGAttributeType.h
//  OpenAttributeGraphCxx

#ifndef OAGAttributeType_h
#define OAGAttributeType_h

#include <OpenAttributeGraph/OAGBase.h>
#include <OpenAttributeGraph/OAGAttributeTypeFlags.h>
#include <OpenAttributeGraph/OAGClosure.h>
#include <OpenAttributeGraph/OAGGraph.h>
#include <OpenAttributeGraph/OAGTypeID.h>

OAG_ASSUME_NONNULL_BEGIN

typedef struct OAGAttributeType OAGAttributeType;

typedef struct OAG_SWIFT_NAME(_AttributeVTable) OAGAttributeVTable {
    unsigned long version;
    void (*_Nullable type_destroy)(OAGAttributeType *);
    void (*_Nullable self_destroy)(const OAGAttributeType *, void *);
    CFStringRef _Nullable (*_Nullable self_description)(const OAGAttributeType *, const void *);
    CFStringRef _Nullable (*_Nullable value_description)(const OAGAttributeType *, const void *);
    void (*_Nullable update_default)(const OAGAttributeType *, void *);
} OAGAttributeVTable;

typedef struct OAG_SWIFT_NAME(_AttributeType) OAGAttributeType {
    OAGTypeID self_id;
    OAGTypeID value_id;
    OAGClosureStorage update;
    const OAGAttributeVTable *vtable;
    OAGAttributeTypeFlags flags;

    uint32_t internal_offset;
    const unsigned char *_Nullable value_layout;

    struct {
        OAGTypeID type_id;
        const void *witness_table;
    } body_conformance;
} OAGAttributeType;

OAG_EXTERN_C_BEGIN

// GUESS: a type and a vtable that do nothing, for where one has to be given.
OAG_EXPORT
const OAGAttributeVTable OAGAttributeNullVTable;

OAG_EXPORT
const OAGAttributeType OAGAttributeNullType;

// GUESS: the signature, and that `update` of the made type is a swiftcall thunk taking the body, the attribute and its
// context. `make` is called once per body type; the result is a small index for OAGGraphCreateAttribute that fits in
// 32 bits.
OAG_EXPORT
OAG_REFINED_FOR_SWIFT
long OAGGraphInternAttributeType(OAGGraphContextRef context, OAGTypeID body,
                                 const OAGAttributeType *(*make)(const void *_Nullable context OAG_SWIFT_CONTEXT) OAG_SWIFT_CC(swift),
                                 const void *_Nullable makeContext);

OAG_EXTERN_C_END

OAG_ASSUME_NONNULL_END

#endif /* OAGAttributeType_h */
