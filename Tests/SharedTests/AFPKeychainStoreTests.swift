// AFPKeychainStoreTests.swift
// SharedTests

#if os(macOS)
import Foundation
import Testing
@testable import Shared

@Suite struct AFPKeychainStoreTests {
    @Test func serviceNameAndAccountKey() {
        #expect(AFPKeychainStore.serviceName == "com.codebutler.aftertalk.afp")
        #expect(
            AFPKeychainStore.accountKey(serverKey: "192.168.1.50:548", username: "eric")
                == "eric@192.168.1.50:548"
        )
        #expect(
            AFPKeychainStore.accountKey(serverKey: "65280.226.254", username: "macuser")
                == "macuser@65280.226.254"
        )
    }

    @Test func emptyUsernameReturnsNilOrParamError() {
        #expect(AFPKeychainStore.loadPassword(serverKey: "127.0.0.1:548", username: "") == nil)
        #expect(AFPKeychainStore.savePassword("secret", serverKey: "127.0.0.1:548", username: "") == errSecParam)
    }
}
#endif
