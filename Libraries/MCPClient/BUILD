load("@build_bazel_rules_swift//swift:swift.bzl", "swift_library")

swift_library(
    name = "MCPClient",
    srcs = glob(["Sources/**/*.swift"]),
    module_name = "MCPClient",
    visibility = ["//visibility:public"],
    deps = ["//Vendors/MCP"],
)
