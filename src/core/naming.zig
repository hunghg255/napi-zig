//! Comptime name mapping between Zig and JavaScript conventions.
//!
//! Zig fields and functions are often `snake_case`; JavaScript expects
//! `camelCase`. Both the runtime binding and the `.d.ts` generator use
//! `jsName`, so the two can never disagree.

const std = @import("std");

/// Converts `snake_case` to `camelCase` at comptime.
///
/// Names without a lowercase letter (`MAX_SIZE`) are kept as they are, and
/// so are leading and trailing underscores, however many (`_private`,
/// `__napi_binding_target` -> `__napiBindingTarget`, 1.23; before, only the
/// first leading underscore survived: `_NapiBindingTarget`).
pub fn jsName(comptime name: []const u8) [:0]const u8 {
    comptime {
        var first: usize = 0;
        while (first < name.len and name[first] == '_') first += 1;
        var last: usize = name.len;
        while (last > first and name[last - 1] == '_') last -= 1;
        const middle = name[first..last];
        var has_lower = false;
        var has_underscore = false;
        for (middle) |ch| {
            if (std.ascii.isLower(ch)) has_lower = true;
            if (ch == '_') has_underscore = true;
        }
        if (!has_lower or !has_underscore) return name ++ "";

        var buf: [middle.len]u8 = undefined;
        var len: usize = 0;
        var upper_next = false;
        for (middle) |ch| {
            if (ch == '_') {
                upper_next = true;
                continue;
            }
            buf[len] = if (upper_next) std.ascii.toUpper(ch) else ch;
            upper_next = false;
            len += 1;
        }
        const final = buf[0..len].*;
        return name[0..first] ++ &final ++ name[last..] ++ "";
    }
}

test jsName {
    try std.testing.expectEqualStrings("fooBar", comptime jsName("foo_bar"));
    try std.testing.expectEqualStrings("fooBarBaz", comptime jsName("foo_bar_baz"));
    try std.testing.expectEqualStrings("alreadyCamel", comptime jsName("alreadyCamel"));
    try std.testing.expectEqualStrings("MAX_SIZE", comptime jsName("MAX_SIZE"));
    try std.testing.expectEqualStrings("_private", comptime jsName("_private"));
    try std.testing.expectEqualStrings("x", comptime jsName("x"));
    try std.testing.expectEqualStrings("http2Server", comptime jsName("http2_server"));
    // Leading and trailing underscores are kept, however many (1.23).
    try std.testing.expectEqualStrings("__napiBindingTarget", comptime jsName("__napi_binding_target"));
    try std.testing.expectEqualStrings("_privateField", comptime jsName("_private_field"));
    try std.testing.expectEqualStrings("__proto__", comptime jsName("__proto__"));
    try std.testing.expectEqualStrings("value_", comptime jsName("value_"));
    try std.testing.expectEqualStrings("fooBar__", comptime jsName("foo_bar__"));
    try std.testing.expectEqualStrings("aB", comptime jsName("a__b"));
    try std.testing.expectEqualStrings("___", comptime jsName("___"));
}
