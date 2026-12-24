//
//  MallocZoneTests.swift
//  OpenAttributeGraphShimsTests

#if canImport(Darwin)
import Darwin
import OpenAttributeGraphShims
import Testing

@Suite(.enabled(if: attributeGraphVendor == .oag))
struct MallocZoneTests {
    @Test
    func zonesAreTheOneValuesComeFrom() {
        let zone = malloc_default_zone()
        #expect(__OAGGraphExternalMallocZone() == zone)
        #expect(__OAGGraphVMRegionMallocZone() == zone)
        #expect(__OAGMallocZoneGetCurrentSwiftMetadata() == zone)
    }
}
#endif
