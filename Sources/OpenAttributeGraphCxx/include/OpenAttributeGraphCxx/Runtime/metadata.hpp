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
    const metadata *type; // nullptr: an enum payload whose type cannot be resolved or read
    size_t offset;
    bool indirect; // the enum payload is in a box
    bool strong;   // false for weak, unowned and unmanaged storage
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

    /// Fills `fields` for a struct or a tuple, or with the payload cases of an enum, in tag order.
    /// Returns false for other kinds and for a layout that cannot be read.
    bool read_fields(std::vector<field> &fields) const;

    void append_description(CFMutableStringRef description) const OAG_NOEXCEPT;
}; /* OAG::swift::metadata */
} /* OAG::swift */
} /* OAG */

#endif /* metadata_hpp */
