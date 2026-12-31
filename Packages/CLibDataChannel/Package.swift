// swift-tools-version: 6.2
// Vendored libdatachannel v0.25.1 (DataChannel-only: NO_MEDIA=1, NO_WEBSOCKET=1)
// with libjuice (ICE/STUN/TURN) + usrsctp (SCTP) + plog + CNIOBoringSSL (DTLS 1.2).

import PackageDescription

let package = Package(
    name: "CLibDataChannel",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .library(name: "CLibDataChannel", targets: ["CLibDataChannel"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-nio-ssl", from: "2.29.0"),
    ],
    targets: [
        .target(
            name: "CLibJuice",
            path: "Sources/CLibJuice",
            sources: ["src"],
            publicHeadersPath: "include",
            cSettings: [
                .headerSearchPath("include/juice"),
                .headerSearchPath("src"),
                .define("USE_NETTLE", to: "0"),
                .define("NO_SERVER", to: "1"),
                .define("RELEASE", to: "1", .when(configuration: .release)),
                .define("_GNU_SOURCE", .when(platforms: [.linux])),
            ],
            linkerSettings: [
                .linkedLibrary("pthread", .when(platforms: [.linux])),
            ]
        ),
        .target(
            name: "CUsrSCTP",
            path: "Sources/CUsrSCTP",
            sources: [
                "usrsctplib/netinet/sctp_asconf.c",
                "usrsctplib/netinet/sctp_auth.c",
                "usrsctplib/netinet/sctp_bsd_addr.c",
                "usrsctplib/netinet/sctp_callout.c",
                "usrsctplib/netinet/sctp_cc_functions.c",
                "usrsctplib/netinet/sctp_crc32.c",
                "usrsctplib/netinet/sctp_indata.c",
                "usrsctplib/netinet/sctp_input.c",
                "usrsctplib/netinet/sctp_output.c",
                "usrsctplib/netinet/sctp_pcb.c",
                "usrsctplib/netinet/sctp_peeloff.c",
                "usrsctplib/netinet/sctp_sha1.c",
                "usrsctplib/netinet/sctp_ss_functions.c",
                "usrsctplib/netinet/sctp_sysctl.c",
                "usrsctplib/netinet/sctp_timer.c",
                "usrsctplib/netinet/sctp_userspace.c",
                "usrsctplib/netinet/sctp_usrreq.c",
                "usrsctplib/netinet/sctputil.c",
                "usrsctplib/netinet6/sctp6_usrreq.c",
                "usrsctplib/user_environment.c",
                "usrsctplib/user_mbuf.c",
                "usrsctplib/user_recv_thread.c",
                "usrsctplib/user_socket.c",
            ],
            publicHeadersPath: "include",
            cSettings: [
                .headerSearchPath("include"),
                .headerSearchPath("usrsctplib"),
                .define("__Userspace__"),
                .define("SCTP_SIMPLE_ALLOCATOR"),
                .define("SCTP_PROCESS_LEVEL_LOCKS"),
                .define("__APPLE_USE_RFC_2292", .when(platforms: [.macOS, .iOS, .tvOS, .watchOS, .visionOS])),
                .define("HAVE_SA_LEN", .when(platforms: [.macOS, .iOS, .tvOS, .watchOS, .visionOS])),
                .define("HAVE_SIN_LEN", .when(platforms: [.macOS, .iOS, .tvOS, .watchOS, .visionOS])),
                .define("HAVE_SIN6_LEN", .when(platforms: [.macOS, .iOS, .tvOS, .watchOS, .visionOS])),
                .define("HAVE_SCONN_LEN", .when(platforms: [.macOS, .iOS, .tvOS, .watchOS, .visionOS])),
                .define("_GNU_SOURCE", .when(platforms: [.linux])),
                .unsafeFlags(["-fno-modules"], .when(platforms: [.macOS, .iOS, .tvOS, .watchOS, .visionOS])),
                .unsafeFlags([
                    "-Wno-address-of-packed-member",
                    "-Wno-deprecated-declarations",
                    "-Wno-unused-variable",
                    "-Wno-unused-function",
                    "-Wno-unused-but-set-variable",
                    "-Wno-sign-compare",
                    "-Wno-pointer-sign",
                    "-Wno-missing-field-initializers",
                    "-Wno-incompatible-pointer-types",
                ]),
            ],
            linkerSettings: [
                .linkedLibrary("pthread", .when(platforms: [.linux])),
            ]
        ),
        .target(
            name: "CLibDataChannel",
            dependencies: [
                "CLibJuice",
                "CUsrSCTP",
                .product(name: "NIOSSL", package: "swift-nio-ssl"),
            ],
            path: "Sources/CLibDataChannel",
            sources: ["src"],
            publicHeadersPath: "include",
            cxxSettings: [
                .headerSearchPath("include"),
                .headerSearchPath("include/rtc"),
                .headerSearchPath("priv_include"),
                .headerSearchPath("priv_include/rtc"),
                .headerSearchPath("src"),
                .headerSearchPath("src/impl"),
                .define("RTC_STATIC", to: "1"),
                .define("RTC_EXPORTS", to: "1"),
                .define("RTC_ENABLE_WEBSOCKET", to: "0"),
                .define("RTC_ENABLE_MEDIA", to: "0"),
                .define("USE_GNUTLS", to: "0"),
                .define("USE_MBEDTLS", to: "0"),
                .define("USE_NICE", to: "0"),
                .define("HAVE_SCONN_LEN", .when(platforms: [.macOS, .iOS, .tvOS, .watchOS, .visionOS])),
                .define("_GNU_SOURCE", .when(platforms: [.linux])),
            ],
            linkerSettings: [
                .linkedLibrary("pthread", .when(platforms: [.linux])),
            ]
        ),
    ],
    cLanguageStandard: .c11,
    cxxLanguageStandard: .cxx17
)
