load("@build_bazel_rules_swift//swift:swift.bzl", "swift_library")

swift_library(
    name = "MCP",
    srcs = glob(
        ["Sources/**/*.swift"],
        exclude = ["Sources/Base/Transports/NetworkTransport.swift"],
    ),
    copts = [
        "-package-name",
        "mcp_swift_sdk",
    ],
    module_name = "MCP",
    visibility = ["//visibility:public"],
    deps = [
        "//Vendors/EventSource",
        "@SwiftLog//:Logging",
        "@SwiftSystem//:SystemPackage",
    ],
)
