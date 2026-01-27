// WebDAVPropertyManagerTests.swift
// Tests
//
// Unit tests for WebDAV property management (RFC 4918)

import Foundation
import Testing
@testable import WebDAVServer

@Suite(.serialized) struct WebDAVPropertyManagerTests {

    // MARK: - WebDAVPropertyName Tests

    @Test func propertyNameEquality() {
        let name1 = WebDAVPropertyName(namespace: "DAV:", localName: "getcontentlength")
        let name2 = WebDAVPropertyName(namespace: "DAV:", localName: "getcontentlength")
        let name3 = WebDAVPropertyName(namespace: "DAV:", localName: "getcontenttype")

        #expect(name1 == name2)
        #expect(name1 != name3)
    }

    @Test func propertyNameHashable() {
        let name1 = WebDAVPropertyName(namespace: "DAV:", localName: "test")
        let name2 = WebDAVPropertyName(namespace: "DAV:", localName: "test")

        var set = Set<WebDAVPropertyName>()
        set.insert(name1)
        set.insert(name2)

        #expect(set.count == 1)
    }

    @Test func propertyNameQualifiedName() {
        let name = WebDAVPropertyName(namespace: "DAV:", localName: "getcontentlength")
        #expect(name.qualifiedName == "DAV:getcontentlength")
    }

    @Test func propertyNameIsLive() {
        #expect(WebDAVPropertyName.resourcetype.isLive)
        #expect(WebDAVPropertyName.getcontentlength.isLive)
        #expect(WebDAVPropertyName.getlastmodified.isLive)
        #expect(WebDAVPropertyName.lockdiscovery.isLive)

        let custom = WebDAVPropertyName(namespace: "custom:", localName: "prop")
        #expect(!custom.isLive)
    }

    @Test func propertyNameIsProtected() {
        #expect(WebDAVPropertyName.resourcetype.isProtected)
        #expect(WebDAVPropertyName.getcontentlength.isProtected)
        #expect(WebDAVPropertyName.getetag.isProtected)

        #expect(!WebDAVPropertyName.creationdate.isProtected)
        #expect(!WebDAVPropertyName.displayname.isProtected)
    }

    @Test func appleProperties() {
        #expect(WebDAVPropertyName.appleDoubleHeader.isAppleExtendedAttribute)
        #expect(WebDAVPropertyName.appleFinderInfo.isAppleExtendedAttribute)
        #expect(WebDAVPropertyName.appleResourceFork.isAppleExtendedAttribute)

        #expect(!WebDAVPropertyName.resourcetype.isAppleExtendedAttribute)
    }

    @Test func propertyNameConstants() {
        #expect(WebDAVPropertyName.davNamespace == "DAV:")
        #expect(WebDAVPropertyName.appleNamespace == "http://www.apple.com/webdav_fs/props/")
    }

    // MARK: - WebDAVPropertyManager Tests

    @Test func setAndGetProperty() async throws {
        let manager = WebDAVPropertyManager()
        let name = WebDAVPropertyName(namespace: "custom:", localName: "author")

        try await manager.setProperty(path: "/test/file.txt", name: name, value: "John Doe")

        let value = await manager.getProperty(path: "/test/file.txt", name: name)
        #expect(value == "John Doe")
    }

    @Test func setPropertyNormalizesPath() async throws {
        let manager = WebDAVPropertyManager()
        let name = WebDAVPropertyName(namespace: "custom:", localName: "test")

        // Set without leading slash
        try await manager.setProperty(path: "test/file.txt", name: name, value: "value1")

        // Get with leading slash
        let value = await manager.getProperty(path: "/test/file.txt", name: name)
        #expect(value == "value1")
    }

    @Test func setProtectedPropertyThrows() async {
        let manager = WebDAVPropertyManager()

        do {
            try await manager.setProperty(
                path: "/test.txt",
                name: .resourcetype,
                value: "<D:collection/>"
            )
            Issue.record("Should throw for protected property")
        } catch WebDAVPropertyManager.PropertyError.protectedProperty {
            // Expected
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test func removeProperty() async throws {
        let manager = WebDAVPropertyManager()
        let name = WebDAVPropertyName(namespace: "custom:", localName: "test")

        try await manager.setProperty(path: "/test.txt", name: name, value: "value")

        // Verify property exists
        var value = await manager.getProperty(path: "/test.txt", name: name)
        #expect(value == "value")

        // Remove property
        try await manager.removeProperty(path: "/test.txt", name: name)

        // Verify property is gone
        value = await manager.getProperty(path: "/test.txt", name: name)
        #expect(value == nil)
    }

    @Test func removeNonexistentPropertySucceeds() async throws {
        let manager = WebDAVPropertyManager()
        let name = WebDAVPropertyName(namespace: "custom:", localName: "nonexistent")

        // RFC 4918: removing non-existent property is not an error
        try await manager.removeProperty(path: "/test.txt", name: name)
        // Should not throw
    }

    @Test func removeProtectedPropertyThrows() async {
        let manager = WebDAVPropertyManager()

        do {
            try await manager.removeProperty(path: "/test.txt", name: .getetag)
            Issue.record("Should throw for protected property")
        } catch WebDAVPropertyManager.PropertyError.protectedProperty {
            // Expected
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test func getAllProperties() async throws {
        let manager = WebDAVPropertyManager()
        let name1 = WebDAVPropertyName(namespace: "custom:", localName: "prop1")
        let name2 = WebDAVPropertyName(namespace: "custom:", localName: "prop2")

        try await manager.setProperty(path: "/test.txt", name: name1, value: "value1")
        try await manager.setProperty(path: "/test.txt", name: name2, value: "value2")

        let allProps = await manager.getAllProperties(path: "/test.txt")

        #expect(allProps.count == 2)
        #expect(allProps[name1] == "value1")
        #expect(allProps[name2] == "value2")
    }

    @Test func getAllPropertiesEmpty() async {
        let manager = WebDAVPropertyManager()

        let allProps = await manager.getAllProperties(path: "/nonexistent.txt")
        #expect(allProps.isEmpty)
    }

    @Test func getPropertyNames() async throws {
        let manager = WebDAVPropertyManager()
        let name1 = WebDAVPropertyName(namespace: "custom:", localName: "prop1")
        let name2 = WebDAVPropertyName(namespace: "custom:", localName: "prop2")

        try await manager.setProperty(path: "/test.txt", name: name1, value: "value1")
        try await manager.setProperty(path: "/test.txt", name: name2, value: "value2")

        let names = await manager.getPropertyNames(path: "/test.txt")

        #expect(names.count == 2)
        #expect(names.contains(name1))
        #expect(names.contains(name2))
    }

    @Test func getPropertyNamesEmpty() async {
        let manager = WebDAVPropertyManager()

        let names = await manager.getPropertyNames(path: "/nonexistent.txt")
        #expect(names.isEmpty)
    }

    @Test func removeAllProperties() async throws {
        let manager = WebDAVPropertyManager()
        let name1 = WebDAVPropertyName(namespace: "custom:", localName: "prop1")
        let name2 = WebDAVPropertyName(namespace: "custom:", localName: "prop2")

        try await manager.setProperty(path: "/test.txt", name: name1, value: "value1")
        try await manager.setProperty(path: "/test.txt", name: name2, value: "value2")

        await manager.removeAllProperties(path: "/test.txt")

        let allProps = await manager.getAllProperties(path: "/test.txt")
        #expect(allProps.isEmpty)
    }

    @Test func copyProperties() async throws {
        let manager = WebDAVPropertyManager()
        let name = WebDAVPropertyName(namespace: "custom:", localName: "test")

        try await manager.setProperty(path: "/source.txt", name: name, value: "test value")

        await manager.copyProperties(from: "/source.txt", to: "/dest.txt")

        // Source should still have property
        let sourceValue = await manager.getProperty(path: "/source.txt", name: name)
        #expect(sourceValue == "test value")

        // Dest should have property
        let destValue = await manager.getProperty(path: "/dest.txt", name: name)
        #expect(destValue == "test value")
    }

    @Test func moveProperties() async throws {
        let manager = WebDAVPropertyManager()
        let name = WebDAVPropertyName(namespace: "custom:", localName: "test")

        try await manager.setProperty(path: "/source.txt", name: name, value: "test value")

        await manager.moveProperties(from: "/source.txt", to: "/dest.txt")

        // Source should NOT have property
        let sourceValue = await manager.getProperty(path: "/source.txt", name: name)
        #expect(sourceValue == nil)

        // Dest should have property
        let destValue = await manager.getProperty(path: "/dest.txt", name: name)
        #expect(destValue == "test value")
    }

    // MARK: - PropfindRequestParser Tests

    @Test func parsePropfindEmptyBody() {
        let result = PropfindRequestParser.parse(Data())

        switch result {
        case .allprop(let include):
            #expect(include.isEmpty)
        default:
            Issue.record("Expected allprop for empty body")
        }
    }

    @Test func parsePropfindAllprop() {
        let xml = """
        <?xml version="1.0" encoding="utf-8" ?>
        <D:propfind xmlns:D="DAV:">
            <D:allprop/>
        </D:propfind>
        """

        let result = PropfindRequestParser.parse(xml.data(using: .utf8)!)

        switch result {
        case .allprop:
            #expect(true)
        default:
            Issue.record("Expected allprop")
        }
    }

    @Test func parsePropfindPropname() {
        let xml = """
        <?xml version="1.0" encoding="utf-8" ?>
        <D:propfind xmlns:D="DAV:">
            <D:propname/>
        </D:propfind>
        """

        let result = PropfindRequestParser.parse(xml.data(using: .utf8)!)

        switch result {
        case .propname:
            #expect(true)
        default:
            Issue.record("Expected propname")
        }
    }

    @Test func parsePropfindSpecificProps() {
        let xml = """
        <?xml version="1.0" encoding="utf-8" ?>
        <D:propfind xmlns:D="DAV:">
            <D:prop>
                <D:getcontentlength/>
                <D:getcontenttype/>
            </D:prop>
        </D:propfind>
        """

        let result = PropfindRequestParser.parse(xml.data(using: .utf8)!)

        switch result {
        case .prop(let properties):
            #expect(properties.count == 2)
            #expect(properties.contains { $0.localName == "getcontentlength" })
            #expect(properties.contains { $0.localName == "getcontenttype" })
        default:
            Issue.record("Expected prop with specific properties")
        }
    }

    @Test func parsePropfindInvalidXML() {
        let result = PropfindRequestParser.parse("not xml".data(using: .utf8)!)

        // Should fall back to allprop
        switch result {
        case .allprop:
            #expect(true)
        default:
            Issue.record("Expected allprop fallback")
        }
    }

    // MARK: - ProppatchRequestParser Tests

    @Test func parseProppatchSet() {
        let xml = """
        <?xml version="1.0" encoding="utf-8" ?>
        <D:propertyupdate xmlns:D="DAV:">
            <D:set>
                <D:prop>
                    <D:displayname>New Name</D:displayname>
                </D:prop>
            </D:set>
        </D:propertyupdate>
        """

        let result = ProppatchRequestParser.parse(xml.data(using: .utf8)!)

        #expect(result != nil)
        #expect(result?.count == 1)

        if case .set(let name, let value) = result?.first {
            #expect(name.localName == "displayname")
            #expect(value == "New Name")
        } else {
            Issue.record("Expected set instruction")
        }
    }

    @Test func parseProppatchRemove() {
        let xml = """
        <?xml version="1.0" encoding="utf-8" ?>
        <D:propertyupdate xmlns:D="DAV:">
            <D:remove>
                <D:prop>
                    <D:displayname/>
                </D:prop>
            </D:remove>
        </D:propertyupdate>
        """

        let result = ProppatchRequestParser.parse(xml.data(using: .utf8)!)

        #expect(result != nil)
        #expect(result?.count == 1)

        if case .remove(let name) = result?.first {
            #expect(name.localName == "displayname")
        } else {
            Issue.record("Expected remove instruction")
        }
    }

    @Test func parseProppatchEmptyBody() {
        let result = ProppatchRequestParser.parse(Data())
        #expect(result == nil)
    }

    // MARK: - LockRequestParser Tests

    @Test func parseLockRequestExclusive() {
        let xml = """
        <?xml version="1.0" encoding="utf-8" ?>
        <D:lockinfo xmlns:D="DAV:">
            <D:lockscope><D:exclusive/></D:lockscope>
            <D:locktype><D:write/></D:locktype>
            <D:owner>User Name</D:owner>
        </D:lockinfo>
        """

        let result = LockRequestParser.parse(xml.data(using: .utf8)!)

        #expect(result != nil)

        switch result!.scope {
        case .exclusive:
            #expect(true)
        case .shared:
            Issue.record("Expected exclusive scope")
        }

        #expect(result?.owner == "User Name")
    }

    @Test func parseLockRequestShared() {
        let xml = """
        <?xml version="1.0" encoding="utf-8" ?>
        <D:lockinfo xmlns:D="DAV:">
            <D:lockscope><D:shared/></D:lockscope>
            <D:locktype><D:write/></D:locktype>
        </D:lockinfo>
        """

        let result = LockRequestParser.parse(xml.data(using: .utf8)!)

        #expect(result != nil)

        switch result!.scope {
        case .shared:
            #expect(true)
        case .exclusive:
            Issue.record("Expected shared scope")
        }

        #expect(result?.owner == nil)
    }

    @Test func parseLockRequestEmptyBody() {
        let result = LockRequestParser.parse(Data())
        #expect(result == nil)
    }

    // MARK: - Additional Property Manager Tests

    @Test func setPropertyNormalizesTrailingSlash() async throws {
        let manager = WebDAVPropertyManager()
        let name = WebDAVPropertyName(namespace: "custom:", localName: "test")

        // Set with trailing slash
        try await manager.setProperty(path: "/test/path/", name: name, value: "value1")

        // Get without trailing slash
        let value = await manager.getProperty(path: "/test/path", name: name)
        #expect(value == "value1")
    }

    @Test func getPropertyNonexistent() async {
        let manager = WebDAVPropertyManager()
        let name = WebDAVPropertyName(namespace: "custom:", localName: "nonexistent")

        let value = await manager.getProperty(path: "/nonexistent.txt", name: name)
        #expect(value == nil)
    }

    @Test func copyPropertiesWhenSourceHasNoProperties() async {
        let manager = WebDAVPropertyManager()

        // Copy from non-existent source
        await manager.copyProperties(from: "/nonexistent.txt", to: "/dest.txt")

        // Dest should have no properties
        let props = await manager.getAllProperties(path: "/dest.txt")
        #expect(props.isEmpty)
    }

    @Test func movePropertiesWhenSourceHasNoProperties() async {
        let manager = WebDAVPropertyManager()

        // Move from non-existent source
        await manager.moveProperties(from: "/nonexistent.txt", to: "/dest.txt")

        // Dest should have no properties
        let props = await manager.getAllProperties(path: "/dest.txt")
        #expect(props.isEmpty)
    }

    @Test func removeAllPropertiesNonexistent() async {
        let manager = WebDAVPropertyManager()

        // Should not throw for non-existent path
        await manager.removeAllProperties(path: "/nonexistent.txt")
    }

    @Test func copyPropertiesOverwritesDestination() async throws {
        let manager = WebDAVPropertyManager()
        let name = WebDAVPropertyName(namespace: "custom:", localName: "test")

        // Set property on both source and dest
        try await manager.setProperty(path: "/source.txt", name: name, value: "source value")
        try await manager.setProperty(path: "/dest.txt", name: name, value: "dest value")

        // Copy
        await manager.copyProperties(from: "/source.txt", to: "/dest.txt")

        // Dest should have source's value
        let value = await manager.getProperty(path: "/dest.txt", name: name)
        #expect(value == "source value")
    }

    @Test func movePropertiesOverwritesDestination() async throws {
        let manager = WebDAVPropertyManager()
        let name = WebDAVPropertyName(namespace: "custom:", localName: "test")

        // Set property on both source and dest
        try await manager.setProperty(path: "/source.txt", name: name, value: "source value")
        try await manager.setProperty(path: "/dest.txt", name: name, value: "dest value")

        // Move
        await manager.moveProperties(from: "/source.txt", to: "/dest.txt")

        // Dest should have source's value
        let destValue = await manager.getProperty(path: "/dest.txt", name: name)
        #expect(destValue == "source value")

        // Source should be empty
        let sourceValue = await manager.getProperty(path: "/source.txt", name: name)
        #expect(sourceValue == nil)
    }

    // MARK: - Additional PropfindRequestParser Tests

    @Test func parsePropfindWithInclude() {
        let xml = """
        <?xml version="1.0" encoding="utf-8" ?>
        <D:propfind xmlns:D="DAV:">
            <D:allprop/>
            <D:include>
                <D:lockdiscovery/>
                <D:supportedlock/>
            </D:include>
        </D:propfind>
        """

        let result = PropfindRequestParser.parse(xml.data(using: .utf8)!)

        switch result {
        case .allprop(let include):
            #expect(include.count == 2)
            #expect(include.contains { $0.localName == "lockdiscovery" })
            #expect(include.contains { $0.localName == "supportedlock" })
        default:
            Issue.record("Expected allprop with include")
        }
    }

    @Test func parsePropfindWithNamespacePrefix() {
        let xml = """
        <?xml version="1.0" encoding="utf-8" ?>
        <propfind xmlns="DAV:">
            <prop>
                <getcontentlength/>
            </prop>
        </propfind>
        """

        let result = PropfindRequestParser.parse(xml.data(using: .utf8)!)

        switch result {
        case .prop(let properties):
            #expect(properties.contains { $0.localName == "getcontentlength" })
        default:
            Issue.record("Expected prop with properties")
        }
    }

    @Test func parsePropfindInvalidUTF8() {
        // Invalid UTF-8 bytes
        let invalidData = Data([0xFF, 0xFE, 0x00, 0x01])
        let result = PropfindRequestParser.parse(invalidData)
        #expect(result == nil)
    }

    @Test func parsePropfindCustomNamespaceProperty() {
        let xml = """
        <?xml version="1.0" encoding="utf-8" ?>
        <D:propfind xmlns:D="DAV:" xmlns:custom="http://example.com/">
            <D:prop>
                <custom:myprop/>
            </D:prop>
        </D:propfind>
        """

        let result = PropfindRequestParser.parse(xml.data(using: .utf8)!)

        switch result {
        case .prop(let properties):
            #expect(properties.contains { $0.localName == "myprop" })
        default:
            Issue.record("Expected prop")
        }
    }

    // MARK: - Additional ProppatchRequestParser Tests

    @Test func parseProppatchMultipleInstructions() {
        let xml = """
        <?xml version="1.0" encoding="utf-8" ?>
        <D:propertyupdate xmlns:D="DAV:">
            <D:set>
                <D:prop>
                    <D:displayname>Name 1</D:displayname>
                    <D:creationdate>2024-01-01</D:creationdate>
                </D:prop>
            </D:set>
            <D:remove>
                <D:prop>
                    <D:getcontentlanguage/>
                </D:prop>
            </D:remove>
        </D:propertyupdate>
        """

        let result = ProppatchRequestParser.parse(xml.data(using: .utf8)!)

        #expect(result != nil)
        #expect(result!.count == 3)

        let setInstructions = result!.filter {
            if case .set = $0 { return true }
            return false
        }
        let removeInstructions = result!.filter {
            if case .remove = $0 { return true }
            return false
        }

        #expect(setInstructions.count == 2)
        #expect(removeInstructions.count == 1)
    }

    @Test func parseProppatchSetEmptyValue() {
        let xml = """
        <?xml version="1.0" encoding="utf-8" ?>
        <D:propertyupdate xmlns:D="DAV:">
            <D:set>
                <D:prop>
                    <D:displayname></D:displayname>
                </D:prop>
            </D:set>
        </D:propertyupdate>
        """

        let result = ProppatchRequestParser.parse(xml.data(using: .utf8)!)

        #expect(result != nil)
        if case .set(_, let value) = result!.first {
            #expect(value.isEmpty)
        } else {
            Issue.record("Expected set with empty value")
        }
    }

    @Test func parseProppatchSelfClosingProperty() {
        let xml = """
        <?xml version="1.0" encoding="utf-8" ?>
        <D:propertyupdate xmlns:D="DAV:">
            <D:set>
                <D:prop>
                    <D:displayname/>
                </D:prop>
            </D:set>
        </D:propertyupdate>
        """

        let result = ProppatchRequestParser.parse(xml.data(using: .utf8)!)

        #expect(result != nil)
        if case .set(let name, let value) = result!.first {
            #expect(name.localName == "displayname")
            #expect(value.isEmpty)
        } else {
            Issue.record("Expected set instruction")
        }
    }

    @Test func parseProppatchInvalidUTF8() {
        // Invalid UTF-8 bytes
        let invalidData = Data([0xFF, 0xFE, 0x00, 0x01])
        let result = ProppatchRequestParser.parse(invalidData)
        #expect(result == nil)
    }

    @Test func parseProppatchNoMatchingPatterns() {
        let xml = """
        <?xml version="1.0" encoding="utf-8" ?>
        <D:propertyupdate xmlns:D="DAV:">
        </D:propertyupdate>
        """

        let result = ProppatchRequestParser.parse(xml.data(using: .utf8)!)
        #expect(result == nil)
    }

    // MARK: - Additional LockRequestParser Tests

    @Test func parseLockRequestWithNamespacePrefix() {
        let xml = """
        <?xml version="1.0" encoding="utf-8" ?>
        <lockinfo xmlns="DAV:">
            <lockscope><exclusive/></lockscope>
            <locktype><write/></locktype>
            <owner>Test User</owner>
        </lockinfo>
        """

        let result = LockRequestParser.parse(xml.data(using: .utf8)!)

        #expect(result != nil)
        #expect(result?.owner == "Test User")
    }

    @Test func parseLockRequestInvalidUTF8() {
        // Invalid UTF-8 bytes
        let invalidData = Data([0xFF, 0xFE, 0x00, 0x01])
        let result = LockRequestParser.parse(invalidData)
        #expect(result == nil)
    }

    @Test func parseLockRequestOwnerWithWhitespace() {
        let xml = """
        <?xml version="1.0" encoding="utf-8" ?>
        <D:lockinfo xmlns:D="DAV:">
            <D:lockscope><D:exclusive/></D:lockscope>
            <D:locktype><D:write/></D:locktype>
            <D:owner>
                Test User
            </D:owner>
        </D:lockinfo>
        """

        let result = LockRequestParser.parse(xml.data(using: .utf8)!)

        #expect(result != nil)
        #expect(result?.owner == "Test User")
    }

    @Test func parseLockRequestDefaultsToExclusive() {
        let xml = """
        <?xml version="1.0" encoding="utf-8" ?>
        <D:lockinfo xmlns:D="DAV:">
            <D:locktype><D:write/></D:locktype>
        </D:lockinfo>
        """

        let result = LockRequestParser.parse(xml.data(using: .utf8)!)

        #expect(result != nil)
        switch result!.scope {
        case .exclusive:
            #expect(true)
        case .shared:
            Issue.record("Expected default exclusive scope")
        }
    }

    // MARK: - WebDAVPropertyName Additional Tests

    @Test func propertyNameLivePropertiesSet() {
        // Verify all documented live properties are in the set
        let liveProps = WebDAVPropertyName.liveProperties

        #expect(liveProps.contains(.resourcetype))
        #expect(liveProps.contains(.getcontentlength))
        #expect(liveProps.contains(.getcontenttype))
        #expect(liveProps.contains(.getlastmodified))
        #expect(liveProps.contains(.creationdate))
        #expect(liveProps.contains(.displayname))
        #expect(liveProps.contains(.getetag))
        #expect(liveProps.contains(.lockdiscovery))
        #expect(liveProps.contains(.supportedlock))
    }

    @Test func propertyNameProtectedPropertiesSet() {
        let protectedProps = WebDAVPropertyName.protectedProperties

        #expect(protectedProps.contains(.resourcetype))
        #expect(protectedProps.contains(.getcontentlength))
        #expect(protectedProps.contains(.getcontenttype))
        #expect(protectedProps.contains(.getlastmodified))
        #expect(protectedProps.contains(.getetag))
        #expect(protectedProps.contains(.lockdiscovery))
        #expect(protectedProps.contains(.supportedlock))

        // These should NOT be protected
        #expect(!protectedProps.contains(.creationdate))
        #expect(!protectedProps.contains(.displayname))
    }

    @Test func applePropertyConstants() {
        #expect(WebDAVPropertyName.appleDoubleHeader.namespace == WebDAVPropertyName.appleNamespace)
        #expect(WebDAVPropertyName.appleDoubleHeader.localName == "appledoubleheader")

        #expect(WebDAVPropertyName.appleFinderInfo.namespace == WebDAVPropertyName.appleNamespace)
        #expect(WebDAVPropertyName.appleFinderInfo.localName == "com.apple.FinderInfo")

        #expect(WebDAVPropertyName.appleResourceFork.namespace == WebDAVPropertyName.appleNamespace)
        #expect(WebDAVPropertyName.appleResourceFork.localName == "com.apple.ResourceFork")
    }

    // MARK: - Path Normalization Edge Cases

    @Test func setPropertyPathWithoutLeadingSlash() async throws {
        let manager = WebDAVPropertyManager()
        let name = WebDAVPropertyName(namespace: "custom:", localName: "test")

        // Path without leading slash should get one added
        try await manager.setProperty(path: "file.txt", name: name, value: "value")

        // Should be accessible with leading slash
        let value = await manager.getProperty(path: "/file.txt", name: name)
        #expect(value == "value")
    }

    @Test func removePropertyPathNormalization() async throws {
        let manager = WebDAVPropertyManager()
        let name = WebDAVPropertyName(namespace: "custom:", localName: "test")

        // Set with normalized path
        try await manager.setProperty(path: "/test/file.txt", name: name, value: "value")

        // Remove with trailing slash - should normalize and find it
        try await manager.removeProperty(path: "/test/file.txt/", name: name)

        // Verify removed
        let value = await manager.getProperty(path: "/test/file.txt", name: name)
        #expect(value == nil)
    }

    @Test func getPropertyPathNormalizationEdgeCases() async throws {
        let manager = WebDAVPropertyManager()
        let name = WebDAVPropertyName(namespace: "custom:", localName: "test")

        // Set without leading slash
        try await manager.setProperty(path: "path/to/file", name: name, value: "value1")

        // Get with various path formats
        let value1 = await manager.getProperty(path: "/path/to/file", name: name)
        let value2 = await manager.getProperty(path: "/path/to/file/", name: name)
        let value3 = await manager.getProperty(path: "path/to/file", name: name)

        #expect(value1 == "value1")
        #expect(value2 == "value1")
        #expect(value3 == "value1")
    }

    @Test func getAllPropertiesPathNormalization() async throws {
        let manager = WebDAVPropertyManager()
        let name = WebDAVPropertyName(namespace: "custom:", localName: "test")

        // Set with path without leading slash
        try await manager.setProperty(path: "myfile.txt", name: name, value: "value")

        // Get all with different path formats
        let props1 = await manager.getAllProperties(path: "/myfile.txt")
        let props2 = await manager.getAllProperties(path: "/myfile.txt/")
        let props3 = await manager.getAllProperties(path: "myfile.txt")

        #expect(props1.count == 1)
        #expect(props2.count == 1)
        #expect(props3.count == 1)
    }

    @Test func getPropertyNamesPathNormalization() async throws {
        let manager = WebDAVPropertyManager()
        let name = WebDAVPropertyName(namespace: "custom:", localName: "prop")

        // Set with trailing slash
        try await manager.setProperty(path: "/dir/file/", name: name, value: "value")

        // Get names with different formats
        let names1 = await manager.getPropertyNames(path: "/dir/file")
        let names2 = await manager.getPropertyNames(path: "dir/file")

        #expect(names1.count == 1)
        #expect(names2.count == 1)
    }

    @Test func removeAllPropertiesPathNormalization() async throws {
        let manager = WebDAVPropertyManager()
        let name = WebDAVPropertyName(namespace: "custom:", localName: "test")

        // Set with path
        try await manager.setProperty(path: "/remove/test.txt", name: name, value: "value")

        // Remove with trailing slash
        await manager.removeAllProperties(path: "/remove/test.txt/")

        // Verify removed
        let props = await manager.getAllProperties(path: "/remove/test.txt")
        #expect(props.isEmpty)
    }

    @Test func copyPropertiesPathNormalization() async throws {
        let manager = WebDAVPropertyManager()
        let name = WebDAVPropertyName(namespace: "custom:", localName: "test")

        // Set with path without leading slash
        try await manager.setProperty(path: "source/file.txt", name: name, value: "value")

        // Copy with trailing slashes
        await manager.copyProperties(from: "/source/file.txt/", to: "/dest/file.txt/")

        // Verify copy
        let value = await manager.getProperty(path: "/dest/file.txt", name: name)
        #expect(value == "value")
    }

    @Test func movePropertiesPathNormalization() async throws {
        let manager = WebDAVPropertyManager()
        let name = WebDAVPropertyName(namespace: "custom:", localName: "test")

        // Set with trailing slash
        try await manager.setProperty(path: "/move/source/", name: name, value: "value")

        // Move with different path formats
        await manager.moveProperties(from: "move/source", to: "move/dest/")

        // Verify move
        let sourceValue = await manager.getProperty(path: "/move/source", name: name)
        let destValue = await manager.getProperty(path: "/move/dest", name: name)
        #expect(sourceValue == nil)
        #expect(destValue == "value")
    }

    @Test func rootPathNormalization() async throws {
        let manager = WebDAVPropertyManager()
        let name = WebDAVPropertyName(namespace: "custom:", localName: "test")

        // Set on root
        try await manager.setProperty(path: "/", name: name, value: "root value")

        // Get from root (trailing slash should not remove the only slash)
        let value = await manager.getProperty(path: "/", name: name)
        #expect(value == "root value")
    }

    // MARK: - PropfindRequestParser Additional Tests

    @Test func parsePropfindWithPrefixedInclude() {
        let xml = """
        <?xml version="1.0" encoding="utf-8" ?>
        <D:propfind xmlns:D="DAV:">
            <D:allprop/>
            <D:include>
                <D:getetag/>
            </D:include>
        </D:propfind>
        """

        let result = PropfindRequestParser.parse(xml.data(using: .utf8)!)

        switch result {
        case .allprop(let include):
            #expect(include.count == 1)
            #expect(include.first?.localName == "getetag")
        default:
            Issue.record("Expected allprop with include")
        }
    }

    @Test func parsePropfindPropWithAttributes() {
        let xml = """
        <?xml version="1.0" encoding="utf-8" ?>
        <D:propfind xmlns:D="DAV:">
            <D:prop xmlns:custom="http://example.com/">
                <D:displayname />
            </D:prop>
        </D:propfind>
        """

        let result = PropfindRequestParser.parse(xml.data(using: .utf8)!)

        switch result {
        case .prop(let properties):
            #expect(properties.count == 1)
        default:
            Issue.record("Expected prop")
        }
    }

    // MARK: - Additional Coverage Tests for PropfindRequestParser

    @Test func parsePropfindWithNonPrefixedPropElements() {
        // Test <prop> without D: prefix - hits different regex patterns
        let xml = """
        <?xml version="1.0" encoding="utf-8" ?>
        <propfind xmlns="DAV:">
            <prop>
                <displayname></displayname>
                <getcontentlength />
            </prop>
        </propfind>
        """

        let result = PropfindRequestParser.parse(xml.data(using: .utf8)!)

        switch result {
        case .prop(let properties):
            #expect(properties.contains { $0.localName == "displayname" })
            #expect(properties.contains { $0.localName == "getcontentlength" })
        default:
            Issue.record("Expected prop")
        }
    }

    @Test func parsePropfindWithMixedPrefixProperties() {
        // Test properties with different prefix styles to hit group 4 matching
        let xml = """
        <?xml version="1.0" encoding="utf-8" ?>
        <D:propfind xmlns:D="DAV:" xmlns:c="http://custom.org/">
            <D:prop>
                <c:customProperty/>
                <d:anotherProp/>
            </D:prop>
        </D:propfind>
        """

        let result = PropfindRequestParser.parse(xml.data(using: .utf8)!)

        switch result {
        case .prop(let properties):
            #expect(properties.contains { $0.localName == "customProperty" })
            #expect(properties.contains { $0.localName == "anotherProp" })
        default:
            Issue.record("Expected prop")
        }
    }

    @Test func parseProppatchWithPrefixedNamespaceProperties() {
        // Test proppatch with prefixed namespace to hit alternative parsing paths
        let xml = """
        <?xml version="1.0" encoding="utf-8" ?>
        <propertyupdate xmlns="DAV:">
            <set>
                <prop>
                    <displayname>Test Name</displayname>
                </prop>
            </set>
        </propertyupdate>
        """

        let result = ProppatchRequestParser.parse(xml.data(using: .utf8)!)

        #expect(result != nil)
        if case .set(let name, let value) = result?.first {
            #expect(name.localName == "displayname")
            #expect(value == "Test Name")
        } else {
            Issue.record("Expected set instruction")
        }
    }

    @Test func parseProppatchRemoveWithPrefixedElements() {
        // Test remove instruction with different prefixing to cover group 2 matching
        let xml = """
        <?xml version="1.0" encoding="utf-8" ?>
        <propertyupdate xmlns="DAV:">
            <remove>
                <prop>
                    <customProp/>
                </prop>
            </remove>
        </propertyupdate>
        """

        let result = ProppatchRequestParser.parse(xml.data(using: .utf8)!)

        #expect(result != nil)
        if case .remove(let name) = result?.first {
            #expect(name.localName == "customProp")
        } else {
            Issue.record("Expected remove instruction")
        }
    }

    @Test func parseProppatchSetWithSelfClosingPrefixed() {
        // Test set with self-closing element with prefix - hits group 5 branch
        let xml = """
        <?xml version="1.0" encoding="utf-8" ?>
        <D:propertyupdate xmlns:D="DAV:" xmlns:c="http://custom/">
            <D:set>
                <D:prop>
                    <c:emptyProp/>
                </D:prop>
            </D:set>
        </D:propertyupdate>
        """

        let result = ProppatchRequestParser.parse(xml.data(using: .utf8)!)

        #expect(result != nil)
        if case .set(let name, let value) = result?.first {
            #expect(name.localName == "emptyProp")
            #expect(value.isEmpty)
        } else {
            Issue.record("Expected set instruction")
        }
    }

    @Test func parseLockRequestWithNamespacedOwner() {
        // Test lock request parsing with prefixed owner element
        let xml = """
        <?xml version="1.0" encoding="utf-8" ?>
        <lockinfo xmlns="DAV:">
            <lockscope><exclusive/></lockscope>
            <locktype><write/></locktype>
            <owner>
                <href>http://example.com/user</href>
            </owner>
        </lockinfo>
        """

        let result = LockRequestParser.parse(xml.data(using: .utf8)!)

        #expect(result != nil)
        // Owner should contain the nested href content
        #expect(result?.owner?.contains("href") == true)
    }

    @Test func parsePropfindIncludeWithNonPrefixedElements() {
        // Test allprop with include using non-prefixed elements
        let xml = """
        <?xml version="1.0" encoding="utf-8" ?>
        <propfind xmlns="DAV:">
            <allprop/>
            <include>
                <lockdiscovery/>
                <supportedlock/>
            </include>
        </propfind>
        """

        let result = PropfindRequestParser.parse(xml.data(using: .utf8)!)

        switch result {
        case .allprop(let include):
            #expect(include.count == 2)
        default:
            Issue.record("Expected allprop with include")
        }
    }
}
