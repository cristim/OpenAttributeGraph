//
//  OAGAttributeType.cpp
//  OpenAttributeGraphCxx

#include <OpenAttributeGraph/OAGAttributeType.h>

const OAGAttributeVTable OAGAttributeNullVTable = {};

const OAGAttributeType OAGAttributeNullType = {
    nullptr, nullptr, {nullptr, nullptr}, &OAGAttributeNullVTable, {}, 0, nullptr, {nullptr, nullptr},
};
