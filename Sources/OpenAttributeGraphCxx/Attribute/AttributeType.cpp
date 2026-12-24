//
//  OAGAttributeType.cpp
//  OpenAttributeGraphCxx

#include <OpenAttributeGraph/OAGAttributeType.h>
#include <OpenAttributeGraph/OAGGraph.h>

const OAGAttributeVTable OAGAttributeNullVTable = {};

const OAGAttributeType OAGAttributeNullType = {
    nullptr, nullptr, {nullptr, nullptr}, &OAGAttributeNullVTable, {}, 0, nullptr, {nullptr, nullptr},
};

// For the Swift side of this library. The thunk of a stored closure takes its arguments directly and its context as a
// Swift one, which Swift cannot call from the two words.
extern "C" void *swift_retain(void *object);

extern "C" void OAGSwiftRetainClosureContext(const void *context) {
    swift_retain(const_cast<void *>(context));
}

extern "C" void OAGSwiftCallUpdateClosure(const void *thunk, const void *context, void *body, OAGAttribute attribute) {
    typedef void (*Update)(void *, OAGAttribute, const void *OAG_SWIFT_CONTEXT) OAG_SWIFT_CC(swift);
    reinterpret_cast<Update>(const_cast<void *>(thunk))(body, attribute, context);
}
