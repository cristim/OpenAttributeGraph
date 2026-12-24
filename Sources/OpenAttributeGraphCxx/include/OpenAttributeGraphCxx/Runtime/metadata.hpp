//
//  metadata.hpp
//  OpenAttributeGraphCxx
//
//  Audited for iOS 18.0
//  Status: WIP

#ifndef metadata_hpp
#define metadata_hpp

#include <OpenAttributeGraph/OAGBase.h>

#include <swift/Runtime/Metadata.h>
#include <swift/Runtime/HeapObject.h>
#include <string>
#include <vector>
using namespace swift;

extern "C" OAG_SWIFT_CC(swift)
const Metadata *swift_getTypeByMangledNameInContext(const char *name, size_t length, const void *context,
                                                    const void *const *generic_args);

namespace OAG {
namespace swift {
class metadata;

/// A stored property, a tuple element or the payload of an enum case.
struct field {
    const char *name;     // lives as long as the process: callers keep it
    const metadata *type; // nullptr: the type cannot be resolved
    size_t offset; // the tag, for an enum case
    bool indirect; // the enum payload is in a box
    bool strong;   // false for weak, unowned and unmanaged storage
    bool readable; // false: there is no type, or the value is not stored the way the type says
};

class metadata: public Metadata {
public:
    OAG_INLINE OAG_CONSTEXPR
    Metadata const* getType() const OAG_NOEXCEPT {
        return this;
    }

    OAG_INLINE OAG_CONSTEXPR
    TypeNamePair const name(bool qualified) const OAG_NOEXCEPT {
        return swift_getTypeName(getType(), qualified);
    }

    OAG_INLINE OAG_CONSTEXPR
    MetadataKind const getKind() const OAG_NOEXCEPT {
        return getType()->getKind();
    }

    OAG_INLINE OAG_CONSTEXPR
    TypeContextDescriptor const* descriptor() const OAG_NOEXCEPT {
        switch (getKind()) {
            case MetadataKind::Class: {
                const auto cls = static_cast<const ClassMetadata *>(getType());
                #if SWIFT_OBJC_INTEROP
                // We may build this with a newer OS SDK but run on old OS.
                // So instead of using `isTypeMetadata` / `(Data & SWIFT_CLASS_IS_SWIFT_MASK)`,
                // we manully use 3 here to check isTypeMetadata
                if ((cls->Data & 3) == 0) return nullptr;
                #endif
                return cls->getDescription();
            }
            case MetadataKind::Struct:
            case MetadataKind::Enum:
            case MetadataKind::Optional: {
                return static_cast<const TargetValueMetadata<InProcess> *>(getType())->Description;
            }
            default:
                return nullptr;
        }
    }

    OAG_INLINE OAG_CONSTEXPR
    TypeContextDescriptor const* nominal_descriptor() const OAG_NOEXCEPT {
        auto descriptor = this->descriptor();
        if (descriptor == nullptr) {
            return nullptr;
        }
        switch(descriptor->getKind()) {
            case ContextDescriptorKind::Struct:
            case ContextDescriptorKind::Enum:
                return descriptor;
            default:
                return nullptr;
        }
    }

    /// False if values of this type cannot be copied, or if that cannot be told.
    bool is_copyable() const;

    /// Fills `fields` for a struct, a tuple or a class (superclasses first), or with the cases of an enum that have
    /// a payload, in tag order. Returns false for other kinds and for a layout that cannot be listed.
    bool read_fields(std::vector<field> &fields) const;

    /// For an enum: the number of cases whose payload takes space. Their tags come first.
    size_t num_payload_cases() const;

    /// True for a type imported from C, whose fields leave out bitfields and unions.
    bool is_imported() const;

    /// A digest of the name and the layout: equal for one type within one run. The names of local and private types
    /// hold an address, so their signatures differ between runs and must not be stored.
    void signature(uint8_t (&bytes)[20]) const;

    /// The name of the type without module names.
    void append_description(CFMutableStringRef description) const OAG_NOEXCEPT;
}; /* OAG::swift::metadata */

/// A copy of an enum value, projected to its payload so that the original is not modified.
class payload_copy {
    const field &_case;
    alignas(16) unsigned char _inline[64];
    size_t _alignment;
    void *_buffer;

public:
    payload_copy(const metadata *type, const field &enum_case, const void *value);
    ~payload_copy();
    payload_copy(const payload_copy &) = delete;

    const unsigned char *data() const { return static_cast<const unsigned char *>(_buffer); }
};
} /* OAG::swift */
} /* OAG */

#endif /* metadata_hpp */
