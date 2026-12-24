//
//  OAGTypeID.cpp
//  OpenAttributeGraphCxx
//
//  Audited for iOS 18.0
//  Status: WIP

#include <OpenAttributeGraph/OAGTypeID.h>
#include <OpenAttributeGraphCxx/Runtime/metadata.hpp>
#include <OpenAttributeGraphCxx/Misc/assert.hpp>

#include <swift/Runtime/Metadata.h>
#include <swift/Runtime/HeapObject.h>
#include <algorithm>

using OAG::swift::field;
using OAG::swift::metadata;
using OAG::swift::payload_copy;

namespace {

// Which kinds of type the options ask for: structs and tuples without a flag for classes or enums.
bool is_requested(MetadataKind kind, OAGTypeApplyOptions options) {
    switch (kind) {
        case MetadataKind::Struct:
        case MetadataKind::Tuple:
            return (options & (OAGTypeApplyOptionsEnumerateClassFields | OAGTypeApplyOptionsEnumerateEnumCases)) == 0;
        case MetadataKind::Class:
            return (options & OAGTypeApplyOptionsEnumerateClassFields) != 0;
        case MetadataKind::Enum:
        case MetadataKind::Optional:
            return (options & OAGTypeApplyOptionsEnumerateEnumCases) != 0;
        default:
            return false;
    }
}

template <typename Body>
bool apply_fields(const void *type_id, OAGTypeApplyOptions options, Body body) {
    auto type = static_cast<const metadata *>(type_id);
    std::vector<field> fields;
    if (!is_requested(type->getKind(), options) || !type->read_fields(fields)) {
        return false;
    }
    bool is_enum = type->getKind() == MetadataKind::Enum || type->getKind() == MetadataKind::Optional;
    if (is_enum && fields.empty()) {
        return false;
    }
    for (auto &member : fields) {
        if (member.type == nullptr) {
            if (options & OAGTypeApplyOptionsContinueAfterUnknownField) {
                continue;
            }
            return false;
        }
        if (!body(member.name.c_str(), is_enum ? 0 : member.offset, member.type)) {
            return false;
        }
    }
    return true;
}

// `value` is changed while `body` runs unless it is copied first, and keeps what `body` writes to the payload.
template <typename Body>
bool apply_enum_data(const metadata *type, void *value, bool is_mutable, Body body) {
    auto kind = type->getKind();
    std::vector<field> cases;
    if ((kind != MetadataKind::Enum && kind != MetadataKind::Optional) ||
        !type->getValueWitnesses()->flags.hasEnumWitnesses() || !type->read_fields(cases)) {
        return false;
    }
    auto enum_value = static_cast<OpaqueValue *>(value);
    size_t tag = type->vw_getEnumTag(enum_value);
    auto found = std::find_if(cases.begin(), cases.end(), [&](const field &member) { return member.offset == tag; });
    if (found == cases.end() || !found->readable) {
        return false;
    }
    const field &enum_case = *found;
    size_t stored = type->num_payload_cases();
    auto call = [&](const void *payload) {
        if (enum_case.indirect) {
            size_t mask = enum_case.type->getValueWitnesses()->getAlignmentMask();
            auto box = *static_cast<const unsigned char *const *>(payload);
            payload = box + ((sizeof(HeapObject) + mask) & ~mask);
        }
        body(tag, enum_case.type, const_cast<void *>(payload));
    };
    // An empty payload has nothing to project, and a single payload is stored as it is.
    if (tag >= stored || (stored == 1 && !(is_mutable && enum_case.indirect))) {
        call(value);
    } else if (!is_mutable && type->is_copyable()) {
        payload_copy copy(type, enum_case, value);
        call(copy.data());
    } else {
        // A value that cannot be copied is projected where it is and restored.
        type->vw_destructiveProjectEnumData(enum_value);
        if (is_mutable && enum_case.indirect) {
            // Other copies of the value share the box.
            swift_makeBoxUnique(enum_value, enum_case.type, enum_case.type->getValueWitnesses()->getAlignmentMask());
        }
        call(value);
        type->vw_destructiveInjectEnumTag(enum_value, tag);
    }
    return true;
}

} // namespace

OAGTypeKind OAGTypeGetKind(OAGTypeID typeID) {
    auto metadata = reinterpret_cast<OAG::swift::metadata const*>(typeID);
    switch (metadata->getKind()) {
        case swift::MetadataKind::Class: // 0x0
            return OAGTypeKindClass;
        case swift::MetadataKind::Struct: // 0x200
            return OAGTypeKindStruct;
        case swift::MetadataKind::Enum: // 0x201
            return OAGTypeKindEnum;
        case swift::MetadataKind::Optional: // 0x202
            return OAGTypeKindOptional;
        case swift::MetadataKind::Tuple: // 0x301
            return OAGTypeKindTuple;
        case swift::MetadataKind::Function: // 0x302
            return OAGTypeKindFunction;
        case swift::MetadataKind::Existential: // 0x303
            return OAGTypeKindExistential;
        case swift::MetadataKind::Metatype: // 0x304
            return OAGTypeKindMetatype;
        default:
            return OAGTypeKindNone;
    }
}

void OAGTypeApplyFields(const void *type, const void *block, void *context) {
    typedef void (*Body)(const char *, size_t, const void *, OAG_SWIFT_CONTEXT void *) OAG_SWIFT_CC(swift);
    apply_fields(type, OAGTypeApplyOptionsEnumerateStructFields,
                 [&](const char *name, size_t offset, const metadata *field_type) {
                     reinterpret_cast<Body>(const_cast<void *>(block))(name, offset, field_type, context);
                     return true;
                 });
}

bool OAGTypeApplyFields2(const void *type, OAGTypeApplyOptions options, const void *block, void *context) {
    typedef bool (*Body)(const char *, size_t, const void *, OAG_SWIFT_CONTEXT void *) OAG_SWIFT_CC(swift);
    return apply_fields(type, options, [&](const char *name, size_t offset, const metadata *field_type) {
        return reinterpret_cast<Body>(const_cast<void *>(block))(name, offset, field_type, context);
    });
}

#if OPENATTRIBUTEGRAPH_RELEASE >= OPENATTRIBUTEGRAPH_RELEASE_2024

uint32_t OAGTypeGetEnumTag(OAGTypeID typeID, const void *value) {
    auto metadata = reinterpret_cast<OAG::swift::metadata const*>(typeID);
    auto vwt = metadata->getValueWitnesses();
    if (!swift::EnumValueWitnessTable::classof(vwt)) {
        OAG::precondition_failure("not an enum type: %s", metadata->name(false).data);
    }
    auto enum_vwt = static_cast<const swift::EnumValueWitnessTable *>(vwt);
    return enum_vwt->getEnumTag(static_cast<const swift::OpaqueValue *>(value), metadata);
}

void OAGTypeProjectEnumData(OAGTypeID typeID, void *value) {
    auto metadata = reinterpret_cast<OAG::swift::metadata const*>(typeID);
    auto vwt = metadata->getValueWitnesses();
    if (!swift::EnumValueWitnessTable::classof(vwt)) {
        OAG::precondition_failure("not an enum type: %s", metadata->name(false).data);
    }
    auto enum_vwt = static_cast<const swift::EnumValueWitnessTable *>(vwt);
    enum_vwt->destructiveProjectEnumData(static_cast<swift::OpaqueValue *>(value), metadata);
}

void OAGTypeInjectEnumTag(OAGTypeID typeID, uint32_t tag, void *value) {
    auto metadata = reinterpret_cast<OAG::swift::metadata const*>(typeID);
    auto vwt = metadata->getValueWitnesses();
    if (!swift::EnumValueWitnessTable::classof(vwt)) {
        OAG::precondition_failure("not an enum type: %s", metadata->name(false).data);
    }
    auto enum_vwt = static_cast<const swift::EnumValueWitnessTable *>(vwt);
    return enum_vwt->destructiveInjectEnumTag(static_cast<swift::OpaqueValue *>(value), tag, metadata);
}

#endif /* OPENATTRIBUTEGRAPH_RELEASE */

bool OAGTypeApplyEnumData(OAGTypeID type, const void *value,
                          void (*body)(size_t, OAGTypeID, const void *, const void *_Nullable OAG_SWIFT_CONTEXT)
                              OAG_SWIFT_CC(swift),
                          const void *context) {
    return apply_enum_data(reinterpret_cast<const metadata *>(type), const_cast<void *>(value), false,
                           [&](size_t tag, const metadata *payload_type, void *payload) {
                               body(tag, reinterpret_cast<OAGTypeID>(payload_type), payload, context);
                           });
}

bool OAGTypeApplyMutableEnumData(OAGTypeID type, void *value,
                                 void (*body)(size_t, OAGTypeID, void *, const void *_Nullable OAG_SWIFT_CONTEXT)
                                     OAG_SWIFT_CC(swift),
                                 const void *context) {
    return apply_enum_data(reinterpret_cast<const metadata *>(type), value, true,
                           [&](size_t tag, const metadata *payload_type, void *payload) {
                               body(tag, reinterpret_cast<OAGTypeID>(payload_type), payload, context);
                           });
}

CFStringRef OAGTypeDescription(OAGTypeID typeID) {
    CFMutableStringRef ref = CFStringCreateMutable(CFAllocatorGetDefault(), 0);
    auto metadata = reinterpret_cast<OAG::swift::metadata const*>(typeID);
    metadata->append_description(ref);
    return ref;
}

#if OPENATTRIBUTEGRAPH_RELEASE >= OPENATTRIBUTEGRAPH_RELEASE_2024

OAGTypeSignature const OAGTypeGetSignature(OAGTypeID typeID) {
    OAGTypeSignature signature;
    reinterpret_cast<OAG::swift::metadata const*>(typeID)->signature(signature.bytes);
    return signature;
}
void const* OAGTypeGetDescriptor(OAGTypeID typeID) {
    auto metadata = reinterpret_cast<OAG::swift::metadata const*>(typeID);
    return metadata->descriptor();
}

#endif /* OPENATTRIBUTEGRAPH_RELEASE */

void const* OAGTypeNominalDescriptor(OAGTypeID typeID) {
    auto metadata = reinterpret_cast<OAG::swift::metadata const*>(typeID);
    return metadata->nominal_descriptor();
}

char const* OAGTypeNominalDescriptorName(OAGTypeID typeID) {
    auto metadata = reinterpret_cast<OAG::swift::metadata const*>(typeID);
    auto nominal_descriptor = metadata->nominal_descriptor();
    if (nominal_descriptor == nullptr) {
        return nullptr;
    }
    return nominal_descriptor->Name.get();
}
