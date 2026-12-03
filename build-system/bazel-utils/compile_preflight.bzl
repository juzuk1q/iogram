load("@build_bazel_rules_apple//apple/internal:transition_support.bzl", "transition_support")

def _compile_preflight_impl(ctx):
    return [DefaultInfo(files = depset(transitive = [
        dep[DefaultInfo].files
        for dep in ctx.attr.libraries
    ]))]

# Use the Apple split transition that configures the app's library dependencies.
compile_preflight = rule(
    implementation = _compile_preflight_impl,
    attrs = {
        "libraries": attr.label_list(cfg = transition_support.apple_platform_split_transition),
        "minimum_os_version": attr.string(mandatory = True),
        "platform_type": attr.string(default = "ios"),
        "_allowlist_function_transition": attr.label(
            default = "@bazel_tools//tools/allowlists/function_transition_allowlist",
        ),
    },
)
