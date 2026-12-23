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

extern "C" OAG_SWIFT_CC(swift)
const Metadata *swift_getTypeByMangledNameInContext(const char *name, size_t length, const void *context,
                                                    const void *const *generic_args);

namespace {

// Symbolic references embed offsets that may contain zero bytes, so strlen is not enough.
size_t mangled_name_length(const char *name) {
    const char *end = name;
    while (*end != '\0') {
        if (*end >= 0x01 && *end <= 0x17) {
            end += 1 + sizeof(int32_t);
        } else if (*end >= 0x18 && *end <= 0x1f) {
            end += 1 + sizeof(void *);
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

} // namespace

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

    auto generic_args = reinterpret_cast<const void *const *>(getGenericArgs());
    for (size_t i = 0; i < count; ++i) {
        auto &record = records->getFields()[i];
        const Metadata *type = nullptr;
        bool strong = true;
        if (record.hasMangledTypeName()) {
            const char *name = record.MangledTypeName.get();
            size_t length = mangled_name_length(name);
            type = swift_getTypeByMangledNameInContext(name, length, context, generic_args);
            // Xw, Xo and Xu: weak, unowned and unmanaged storage of the named type
            strong = !(length >= 2 && name[length - 2] == 'X' && std::strchr("wou", name[length - 1]));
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
