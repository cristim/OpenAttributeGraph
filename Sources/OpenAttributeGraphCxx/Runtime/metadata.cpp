//
//  metadata.cpp
//  OpenAttributeGraphCxx
//
//  Audited for iOS 18.0
//  Status: WIP

#include <OpenAttributeGraphCxx/Runtime/metadata.hpp>

#include <swift/RemoteInspection/Records.h>
#include <cstring>

using OAG::swift::field;
using OAG::swift::metadata;

namespace {

// Symbolic references embed offsets that may contain zero bytes, so strlen is not enough.
// `literal` is set to the start of the characters after the last one.
size_t mangled_name_length(const char *name, const char *&literal) {
    const char *end = name;
    literal = name;
    while (*end != '\0') {
        if (*end >= 0x01 && *end <= 0x17) {
            end += 1 + sizeof(int32_t);
            literal = end;
        } else if (*end >= 0x18 && *end <= 0x1f) {
            end += 1 + sizeof(void *);
            literal = end;
        } else {
            ++end;
        }
    }
    return end - name;
}

// The fields of an imported C type leave out bitfields and unions.
bool is_imported(const TargetContextDescriptor<InProcess> *context) {
    while (context != nullptr && context->getKind() != ContextDescriptorKind::Module) {
        context = context->Parent.get();
    }
    return context == nullptr ||
        std::strcmp(static_cast<const TargetModuleContextDescriptor<InProcess> *>(context)->Name.get(), "__C") == 0;
}

// Struct fields, enum payloads and the tuples and optionals in them store a concrete metatype in no bytes, but the
// metadata of those types counts a pointer for it.
bool contains_metatype(const Metadata *type) {
    switch (type->getKind()) {
        case MetadataKind::Metatype:
            return true;
        case MetadataKind::Optional: {
            auto optional = static_cast<const EnumMetadata *>(type);
            auto words = reinterpret_cast<const Metadata *const *>(type);
            return contains_metatype(words[optional->getDescription()->getGenericArgumentOffset()]);
        }
        case MetadataKind::Tuple: {
            auto tuple = static_cast<const TupleTypeMetadata *>(type);
            for (size_t i = 0; i < tuple->NumElements; ++i) {
                if (contains_metatype(tuple->getElement(i).Type)) {
                    return true;
                }
            }
            return false;
        }
        default:
            return false;
    }
}

// Metadata made at run time says it is copyable whatever its arguments are, so the descriptor is asked too.
template <typename Descriptor>
bool is_copyable_value(const Descriptor *descriptor, const Metadata *type) {
    auto inverted = static_cast<const TargetContextDescriptor<InProcess> *>(descriptor)->getInvertedProtocols();
    if (inverted == nullptr || !inverted->containsCopyable()) {
        return true;
    }
    if (!descriptor->hasConditionalInvertedProtocols() ||
        !descriptor->getConditionalInvertedProtocols().containsCopyable()) {
        return false;
    }
    // Packs and values change the layout of the arguments: not walked.
    auto &flags = descriptor->getGenericContextHeader().Flags;
    if (flags.hasTypePacks() || flags.hasValues()) {
        return false;
    }
    auto arguments = reinterpret_cast<const metadata *const *>(type) + descriptor->getGenericArgumentOffset();
    for (auto parameter : descriptor->getGenericParams()) {
        if (parameter.hasKeyArgument() && !(*arguments++)->is_copyable()) {
            return false;
        }
    }
    return true;
}

} // namespace

bool metadata::is_copyable() const {
    if (!getValueWitnesses()->flags.isCopyable()) {
        return false;
    }
    switch (getKind()) {
        case MetadataKind::Struct:
            return is_copyable_value(static_cast<const TargetStructDescriptor<InProcess> *>(descriptor()), this);
        case MetadataKind::Enum:
        case MetadataKind::Optional:
            return is_copyable_value(static_cast<const TargetEnumDescriptor<InProcess> *>(descriptor()), this);
        default:
            return true;
    }
}

bool metadata::read_fields(std::vector<field> &fields) const {
    if (getKind() == MetadataKind::Tuple) {
        auto tuple = static_cast<const TupleTypeMetadata *>(getType());
        for (size_t i = 0; i < tuple->NumElements; ++i) {
            auto &element = tuple->getElement(i);
            fields.push_back({static_cast<const metadata *>(element.Type), element.Offset, false, true});
        }
        return true;
    }

    bool is_struct = getKind() == MetadataKind::Struct;
    if (!is_struct && getKind() != MetadataKind::Enum && getKind() != MetadataKind::Optional) {
        return false;
    }
    auto context = descriptor();
    auto records = context->Fields.get();
    if (records == nullptr || is_imported(context)) {
        return false;
    }

    size_t count;
    const uint32_t *offsets = nullptr;
    if (is_struct) {
        auto struct_metadata = static_cast<const StructMetadata *>(getType());
        count = struct_metadata->getDescription()->NumFields;
        offsets = struct_metadata->getFieldOffsets();
        // A sized struct without stored properties has a raw layout.
        if (records->getFields().size() != count || (count == 0 && vw_size() != 0)) {
            return false;
        }
    } else {
        count = static_cast<const TargetEnumDescriptor<InProcess> *>(context)->getNumPayloadCases();
        if (records->getFields().size() < count) {
            return false;
        }
    }

    // Not getGenericArgs(), which needs a function that libswiftCore does not export.
    const void *const *generic_args = nullptr;
    if (context->isGeneric()) {
        int32_t offset = is_struct
            ? static_cast<const TargetStructDescriptor<InProcess> *>(context)->getGenericArgumentOffset()
            : static_cast<const TargetEnumDescriptor<InProcess> *>(context)->getGenericArgumentOffset();
        generic_args = reinterpret_cast<const void *const *>(getType()) + offset;
    }
    for (size_t i = 0; i < count; ++i) {
        auto &record = records->getFields()[i];
        const Metadata *type = nullptr;
        bool strong = true;
        if (record.hasMangledTypeName()) {
            const char *name = record.MangledTypeName.get();
            const char *literal;
            size_t length = mangled_name_length(name, literal);
            type = swift_getTypeByMangledNameInContext(name, length, context, generic_args);
            // Xw, Xo and Xu: weak, unowned and unmanaged storage of the named type
            const char *end = name + length;
            strong = !(end - literal >= 2 && end[-2] == 'X' && (end[-1] == 'w' || end[-1] == 'o' || end[-1] == 'u'));
        }
        if (type != nullptr && contains_metatype(type)) {
            type = nullptr;
        }
        if (type == nullptr && is_struct) {
            return false;
        }
        fields.push_back({static_cast<const metadata *>(type), is_struct ? offsets[i] : 0,
                          record.isIndirectCase(), strong});
    }
    return true;
}

void metadata::append_description(CFMutableStringRef description) const OAG_NOEXCEPT {
    // TODO
}
