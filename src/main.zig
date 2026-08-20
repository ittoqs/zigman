const std = @import("std");
const parser = @import("parser.zig");
const executor = @import("executor.zig");
const ui = @import("ui.zig");
const env = @import("env.zig");

const c = @cImport({
    @cInclude("linenoise.h");
});

fn translateError(err: anyerror) []const u8 {
    return switch (err) {
        error.FileNotFound => "Perintah atau file tidak ditemukan.",
        error.AccessDenied => "Akses ditolak.",
        error.NotDir => "Bukan sebuah direktori.",
        error.OutOfMemory => "Kehabisan memori.",
        error.InvalidWtf8 => "Terdapat karakter tidak valid.",
        error.ProcessNotFound => "Proses tidak ditemukan.",
        error.StreamTooLong => "Stream terlalu panjang.",
        error.SystemResources => "Sumber daya sistem tidak mencukupi.",
        error.SymLinkLoop => "Terlalu banyak symbolic link.",
        error.NameTooLong => "Nama file terlalu panjang.",
        error.NoSpaceLeft => "Tidak ada ruang tersisa di penyimpanan.",
        error.DiskQuota => "Kuota disk penuh.",
        error.FileBusy => "File sedang digunakan.",
        error.InvalidExe => "File eksekusi tidak valid.",
        error.Unexpected => "Kesalahan yang tidak terduga.",
        else => @errorName(err),
    };
}

fn sigintHandler(sig: i32) callconv(.C) void {
    _ = sig;
}

pub fn main() !void {
    // Gunakan dummy handler untuk SIGINT (Ctrl+C) agar behaviour reset ke default pada child process.
    if (@import("builtin").os.tag != .windows) {
        const act = std.posix.Sigaction{
            .handler = .{ .handler = sigintHandler },
            .mask = std.posix.empty_sigset,
            .flags = 0,
        };
        try std.posix.sigaction(std.posix.SIG.INT, &act, null);
    }

    // Menyiapkan allocator untuk membaca argumen
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    // Mengambil argumen dari command line
    const args = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, args);

    // Menyiapkan standar output dengan buffer untuk performa yang lebih baik
    const stdout_file = std.io.getStdOut().writer();
    var bw = std.io.bufferedWriter(stdout_file);
    const stdout = bw.writer();

    if (args.len > 1) {
        const expanded_path = try env.expandTilde(allocator, args[1]);
        defer {
            if (expanded_path.ptr != args[1].ptr) {
                allocator.free(expanded_path);
            }
        }

        if (env.changeDirectory(expanded_path)) {
            try ui.processArgs(args, stdout);
        } else |err| {
            try stdout.print("Gagal pindah ke direktori '{s}': {s}\n", .{expanded_path, translateError(err)});
        }
    } else {
        try ui.processArgs(args, stdout);
    }
    try bw.flush();

    // Arena Allocator untuk manajemen memori REPL
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const arena_alloc = arena.allocator();

    while (true) {
        // Reset memori arena setiap siklus IO
        _ = arena.reset(.retain_capacity);

        const line_ptr = c.linenoise("zigman> ");
        if (line_ptr == null) {
            break; // EOF (Ctrl+D)
        }
        defer std.c.free(line_ptr);

        const input_line = std.mem.span(line_ptr);
        const trimmed_input = std.mem.trim(u8, input_line, " \t\r\n");

        if (trimmed_input.len > 0) {
            _ = c.linenoiseHistoryAdd(line_ptr);

            var iter = parser.CommandIterator{ .input = trimmed_input };
            var cmd_args = std.ArrayList([]const u8).init(arena_alloc);

            while (iter.next()) |token| {
                try cmd_args.append(token);
            }

            if (cmd_args.items.len > 0) {
                const cmd = cmd_args.items[0];
                if (std.mem.eql(u8, cmd, "cd")) {
                    if (cmd_args.items.len > 1) {
                        const expanded_dir = try env.expandTilde(arena_alloc, cmd_args.items[1]);
                        env.changeDirectory(expanded_dir) catch |err| {
                            try stdout.print("Gagal pindah direktori: {s}\n", .{translateError(err)});
                            try bw.flush();
                        };
                    } else {
                        try stdout.print("Penggunaan: cd <direktori>\n", .{});
                        try bw.flush();
                    }
                } else if (std.mem.eql(u8, cmd, "exit")) {
                    break;
                } else if (std.mem.eql(u8, cmd, "clear")) {
                    c.linenoiseClearScreen();
                } else {
                    // Parse sebagai pipeline
                    const pipeline = parser.parsePipeline(arena_alloc, cmd_args.items) catch |err| {
                        try stdout.print("Gagal parsing perintah: {s}\n", .{translateError(err)});
                        try bw.flush();
                        continue;
                    };

                    executor.executePipeline(arena_alloc, pipeline) catch |err| {
                        try stdout.print("Gagal mengeksekusi perintah: {s}\n", .{translateError(err)});
                        try bw.flush();
                    };
                }
            }
        }
    }
}

comptime {
    _ = @import("parser.zig");
    _ = @import("ui.zig");
}
