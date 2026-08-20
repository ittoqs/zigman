const std = @import("std");

pub fn changeDirectory(dir: []const u8) !void {
    return std.posix.chdir(dir);
}

pub fn expandTilde(allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
    if (path.len == 0 or path[0] != '~') {
        return path;
    }

    // Ekspansi hanya jika string persis "~" atau diawali dengan "~/" atau "~\\"
    if (path.len == 1 or path[1] == '/' or path[1] == '\\') {
        var home: ?[]const u8 = null;
        if (std.process.getEnvVarOwned(allocator, "HOME")) |h| {
            home = h;
        } else |_| {
            if (std.process.getEnvVarOwned(allocator, "USERPROFILE")) |u| {
                home = u;
            } else |_| {}
        }

        if (home) |h| {
            defer allocator.free(h);
            if (path.len == 1) {
                return try allocator.dupe(u8, h);
            } else {
                return try std.fmt.allocPrint(allocator, "{s}{s}", .{h, path[1..]});
            }
        } else {
            return path;
        }
    }
    return path;
}

pub fn expandEnvVars(allocator: std.mem.Allocator, input: []const u8) ![]const u8 {
    if (std.mem.indexOf(u8, input, "$") == null) {
        return input;
    }

    var result = std.ArrayList(u8).init(allocator);
    defer result.deinit();

    var i: usize = 0;
    while (i < input.len) {
        if (input[i] == '$' and i + 1 < input.len) {
            i += 1;
            const start = i;

            // Baca nama variabel (huruf, angka, atau underscore)
            while (i < input.len and (std.ascii.isAlphanumeric(input[i]) or input[i] == '_')) {
                i += 1;
            }

            const var_name = input[start..i];
            if (var_name.len > 0) {
                if (std.process.getEnvVarOwned(allocator, var_name)) |val| {
                    try result.appendSlice(val);
                    allocator.free(val);
                } else |_| {
                    // Variabel tidak ditemukan, biarkan kosong saja
                }
            } else {
                // String "$" tapi tidak ada nama variabel (misal "$ " di akhir)
                try result.append('$');
            }
        } else {
            try result.append(input[i]);
            i += 1;
        }
    }

    return try result.toOwnedSlice();
}

test "expandEnvVars" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    // Test without variable
    const result1 = try expandEnvVars(allocator, "hello");
    try std.testing.expectEqualStrings("hello", result1);

    // Test with variable (assuming USER or similar exists, but we'll mock behavior if we can't control env for test)
    // Actually, in zig test, environment might be sparse. Let's just run it to see if it parses correctly.
    const result2 = try expandEnvVars(allocator, "$NON_EXISTENT_VAR");
    try std.testing.expectEqualStrings("", result2);

    const result3 = try expandEnvVars(allocator, "hello $NON_EXISTENT_VAR world");
    try std.testing.expectEqualStrings("hello  world", result3);
}
