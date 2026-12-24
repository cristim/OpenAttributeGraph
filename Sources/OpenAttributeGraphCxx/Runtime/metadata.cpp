//
//  metadata.cpp
//  OpenAttributeGraphCxx
//
//  Audited for iOS 18.0
//  Status: WIP

#include <OpenAttributeGraphCxx/Runtime/metadata.hpp>

#include <swift/RemoteInspection/Records.h>
#include <algorithm>
#include <cctype>
#include <cstring>
#include <mutex>
#include <unordered_set>

using OAG::swift::field;
using OAG::swift::metadata;
using OAG::swift::payload_copy;

// From the standard library's mirror, which knows where the field offsets of a resilient class are.
extern "C" OAG_SWIFT_CC(swift) intptr_t swift_reflectionMirror_recursiveCount(const Metadata *type);
extern "C" OAG_SWIFT_CC(swift)
intptr_t swift_reflectionMirror_recursiveChildOffset(const Metadata *type, intptr_t index);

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

const TargetClassDescriptor<InProcess> *class_descriptor(const Metadata *type) {
    return static_cast<const TargetClassDescriptor<InProcess> *>(static_cast<const metadata *>(type)->descriptor());
}

// Null for a root class and below a class that Swift did not define.
const ClassMetadata *superclass_of(const Metadata *type) {
    const Metadata *superclass = static_cast<const ClassMetadata *>(type)->Superclass;
    if (superclass == nullptr || class_descriptor(superclass) == nullptr) {
        return nullptr;
    }
    return static_cast<const ClassMetadata *>(superclass);
}

// Reads the type and name of a field record. `generic_args` are those of the type that declares the field.
field read_record(const swift::reflection::FieldRecord &record, const TargetContextDescriptor<InProcess> *context,
                  const void *const *generic_args) {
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
        // A reference to an accessor function, used for noncopyable field types, answers () when the runtime does
        // not tell the type.
        if (name[0] == '\x09' && type != nullptr && type->getKind() == MetadataKind::Tuple &&
            static_cast<const TupleTypeMetadata *>(type)->NumElements == 0) {
            type = nullptr;
        }
    }
    return {record.FieldName ? record.getFieldName().data() : "", static_cast<const metadata *>(type), 0,
            record.isIndirectCase(), strong, type != nullptr && !contains_metatype(type)};
}

// The stored properties that the class of `type` itself declares.
void read_class_fields(const Metadata *type, std::vector<field> &fields) {
    auto context = class_descriptor(type);
    size_t count = context->NumFields;
    if (count == 0) {
        return;
    }
    auto records = context->Fields.get();
    if (records == nullptr || records->getFields().size() != count) {
        fields.push_back({"", nullptr, 0, false, true, false});
        return;
    }
    auto superclass = superclass_of(type);
    const void *const *generic_args = nullptr;
    if (context->isGeneric()) {
        // The generic arguments of a class start its own members, which follow those of a resilient superclass.
        ptrdiff_t offset = !context->hasResilientSuperclass()
            ? context->getNonResilientGenericArgumentOffset()
            : (superclass->getClassSize() - superclass->getClassAddressPoint()) / sizeof(void *);
        generic_args = reinterpret_cast<const void *const *>(type) + offset;
    }
    intptr_t first = superclass != nullptr ? swift_reflectionMirror_recursiveCount(superclass) : 0;
    for (size_t i = 0; i < count; ++i) {
        auto member = read_record(records->getFields()[i], context, generic_args);
        member.offset = swift_reflectionMirror_recursiveChildOffset(type, first + i);
        fields.push_back(std::move(member));
    }
}

// Tuple labels are not stored as C strings: one copy of each is kept for good.
const char *permanent(const std::string &name) {
    static std::mutex mutex;
    static auto &names = *new std::unordered_set<std::string>();
    std::lock_guard lock(mutex);
    return names.insert(name).first->c_str();
}

void read_tuple_fields(const TupleTypeMetadata *tuple, std::vector<field> &fields) {
    // Each label ends with a space, and an element without one has only the space.
    const char *labels = tuple->Labels;
    for (size_t i = 0; i < tuple->NumElements; ++i) {
        std::string name;
        if (labels != nullptr) {
            while (*labels != '\0' && *labels != ' ') {
                name += *labels++;
            }
            if (*labels == ' ') {
                ++labels;
            }
        }
        if (name.empty()) {
            name = "." + std::to_string(i);
        }
        auto &element = tuple->getElement(i);
        fields.push_back(
            {permanent(name), static_cast<const metadata *>(element.Type), element.Offset, false, true, true});
    }
}

bool is_identifier(char c) {
    auto byte = static_cast<unsigned char>(c);
    return std::isalnum(byte) || c == '_' || c == '$' || byte >= 0x80;
}

// Removes the module of each name in a qualified type name, and the unnamed contexts of local and private types.
std::string unqualified(const std::string &name) {
    std::string result;
    size_t i = 0;
    bool after_self = false;
    while (i < name.size()) {
        if (name.compare(i, 16, "(unknown context") == 0) {
            size_t end = name.find(").", i);
            if (end != std::string::npos) {
                i = end + 2;
                continue;
            }
        }
        if (name.compare(i, 14, "(extension in ") == 0) {
            size_t end = name.find("):", i);
            if (end != std::string::npos) {
                i = end + 2;
                continue;
            }
        }
        if (!is_identifier(name[i])) {
            result += name[i++];
            continue;
        }
        size_t end = i;
        while (end < name.size() && is_identifier(name[end])) {
            ++end;
        }
        // A constraint on an existential names its associated type as Self.Module.Protocol.Name.
        bool starts_path = i == 0 || name[i - 1] != '.' || after_self;
        after_self = name.compare(i, end - i, "Self") == 0;
        bool is_module = starts_path && end < name.size() && name[end] == '.' && !after_self;
        if (is_module) {
            i = end + 1;
        } else {
            result.append(name, i, end - i);
            i = end;
        }
    }
    return result;
}

uint64_t fnv1a(const std::string &bytes, uint64_t seed) {
    uint64_t hash = 0xcbf29ce484222325 ^ seed;
    for (unsigned char byte : bytes) {
        hash = (hash ^ byte) * 0x100000001b3;
    }
    return hash;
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

bool metadata::is_imported() const {
    const TargetContextDescriptor<InProcess> *context = descriptor();
    if (context == nullptr) {
        return false;
    }
    while (context != nullptr && context->getKind() != ContextDescriptorKind::Module) {
        context = context->Parent.get();
    }
    return context == nullptr ||
        std::strcmp(static_cast<const TargetModuleContextDescriptor<InProcess> *>(context)->Name.get(), "__C") == 0;
}

size_t metadata::num_payload_cases() const {
    return static_cast<const TargetEnumDescriptor<InProcess> *>(descriptor())->getNumPayloadCases();
}

bool metadata::read_fields(std::vector<field> &fields) const {
    switch (getKind()) {
        case MetadataKind::Tuple:
            read_tuple_fields(static_cast<const TupleTypeMetadata *>(getType()), fields);
            return true;
        case MetadataKind::Class: {
            if (descriptor() == nullptr) {
                return false;
            }
            std::vector<const Metadata *> hierarchy;
            for (const Metadata *type = getType(); type != nullptr; type = superclass_of(type)) {
                hierarchy.push_back(type);
            }
            for (auto type = hierarchy.rbegin(); type != hierarchy.rend(); ++type) {
                read_class_fields(*type, fields);
            }
            return true;
        }
        case MetadataKind::Struct:
        case MetadataKind::Enum:
        case MetadataKind::Optional:
            break;
        default:
            return false;
    }

    bool is_struct = getKind() == MetadataKind::Struct;
    auto context = descriptor();
    auto records = context->Fields.get();
    if (records == nullptr) {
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
        count = records->getFields().size();
        if (count < num_payload_cases()) {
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
        // A case without a payload has no type. One with an empty payload has, but takes no space.
        if (!is_struct && i >= num_payload_cases() && !record.hasMangledTypeName()) {
            continue;
        }
        auto member = read_record(record, context, generic_args);
        member.offset = is_struct ? offsets[i] : i;
        // The bounds check is for any other type that is stored smaller than its metadata says.
        size_t start = is_struct ? member.offset : 0;
        if (member.readable && !member.indirect && start + member.type->vw_size() > vw_size()) {
            member.readable = false;
        }
        fields.push_back(std::move(member));
    }
    return true;
}

payload_copy::payload_copy(const metadata *type, const field &enum_case, const void *value) : _case(enum_case) {
    size_t size = type->vw_size();
    _alignment = std::max<size_t>(type->getValueWitnesses()->getAlignmentMask() + 1, 16);
    _buffer = size <= sizeof(_inline) && _alignment == 16
        ? _inline
        : ::operator new(size, std::align_val_t(_alignment));
    auto copy = static_cast<OpaqueValue *>(_buffer);
    type->vw_initializeWithCopy(copy, static_cast<OpaqueValue *>(const_cast<void *>(value)));
    type->vw_destructiveProjectEnumData(copy);
}

payload_copy::~payload_copy() {
    if (_case.indirect) {
        swift_release(*static_cast<HeapObject **>(_buffer));
    } else {
        _case.type->vw_destroy(static_cast<OpaqueValue *>(_buffer));
    }
    if (_buffer != _inline) {
        ::operator delete(_buffer, std::align_val_t(_alignment));
    }
}

void metadata::signature(uint8_t (&bytes)[20]) const {
    auto witnesses = getValueWitnesses();
    std::string content = name(true).data;
    auto add = [&](size_t number) { content += ':' + std::to_string(number); };
    add(witnesses->getSize());
    add(witnesses->getStride());
    add(witnesses->getAlignmentMask());
    std::vector<field> fields;
    if (read_fields(fields)) {
        for (auto &member : fields) {
            content += ';';
            content += member.name;
            content += ':';
            content += member.type ? member.type->name(true).data : "?";
            add(member.offset);
            add(member.indirect * 2 + member.strong);
        }
    }
    for (size_t i = 0; i < sizeof(bytes); ++i) {
        bytes[i] = fnv1a(content, i / 8) >> (8 * (i % 8));
    }
}

void metadata::append_description(CFMutableStringRef description) const OAG_NOEXCEPT {
    TypeNamePair qualified = name(true);
    CFStringAppendCString(description, unqualified(std::string(qualified.data, qualified.length)).c_str(),
                          kCFStringEncodingUTF8);
}
