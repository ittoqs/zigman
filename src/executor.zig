const std = @import("std");

const parser = @import("parser.zig");
const env = @import("env.zig");

fn pump(in: std.fs.File, out: std.fs.File, close_out: bool) void {
    var buf: [4096]u8 = undefined;
    while (true) {
        const len = in.read(&buf) catch 0;
        if (len == 0) break;
        out.writeAll(buf[0..len]) catch {
            // Hentikan jika error write (misal BrokenPipe) untuk cegah loop tak terhingga
            break;
        };
    }
    if (close_out) {
        out.close();
    }
    in.close(); // Pastikan file/pipe pembaca (input) juga ditutup.
}

pub fn executePipeline(allocator: std.mem.Allocator, pipeline: std.ArrayList(parser.PipelineSegment)) !void {
    if (pipeline.items.len == 0) return;

    var children = std.ArrayList(*std.process.Child).init(allocator);
    var threads = std.ArrayList(std.Thread).init(allocator);
    var files_to_close = std.ArrayList(std.fs.File).init(allocator);

    defer {
        for (files_to_close.items) |file| {
            file.close();
        }
    }

    var valid_segments = std.ArrayList(parser.PipelineSegment).init(allocator);
    defer valid_segments.deinit();

    for (pipeline.items) |segment| {
        if (segment.args.items.len > 0) {
            try valid_segments.append(segment);
        }
    }

    if (valid_segments.items.len == 0) return;

    for (valid_segments.items) |*segment| {
        for (segment.args.items, 0..) |arg, arg_i| {
            var expanded = try env.expandTilde(allocator, arg);
            expanded = try env.expandEnvVars(allocator, expanded);
            segment.args.items[arg_i] = expanded;
        }
        if (segment.input_redirection) |in| {
            var expanded_in = try env.expandTilde(allocator, in);
            expanded_in = try env.expandEnvVars(allocator, expanded_in);
            segment.input_redirection = expanded_in;
        }
        if (segment.output_redirection) |out| {
            var expanded_out = try env.expandTilde(allocator, out);
            expanded_out = try env.expandEnvVars(allocator, expanded_out);
            segment.output_redirection = expanded_out;
        }
    }

    // Inisialisasi children
    for (valid_segments.items, 0..) |segment, i| {
        var child_ptr = try allocator.create(std.process.Child);
        child_ptr.* = std.process.Child.init(segment.args.items, allocator);
        child_ptr.expand_arg0 = .expand;

        // Behavior default
        child_ptr.stdin_behavior = .Inherit;
        child_ptr.stdout_behavior = .Inherit;
        child_ptr.stderr_behavior = .Inherit;

        // Redirection input atau pipe dari sebelumnya
        if (segment.input_redirection) |_| {
            child_ptr.stdin_behavior = .Pipe;
        } else if (i > 0) {
            // Gunakan pipe hanya jika segment sebelumnya tidak memiliki redirection output
            const prev_segment = valid_segments.items[i - 1];
            if (prev_segment.output_redirection == null) {
                child_ptr.stdin_behavior = .Pipe;
            }
        }

        // Redirection output atau pipe ke berikutnya
        if (segment.output_redirection) |_| {
            child_ptr.stdout_behavior = .Pipe;
        } else if (i < valid_segments.items.len - 1) {
            // Gunakan pipe hanya jika segment berikutnya tidak memiliki redirection input
            const next_segment = valid_segments.items[i + 1];
            if (next_segment.input_redirection == null) {
                child_ptr.stdout_behavior = .Pipe;
            }
        }

        try children.append(child_ptr);
    }

    if (children.items.len == 0) return;

    // Jalankan children
    for (children.items) |child| {
        try child.spawn();
    }

    // Siapkan pumping
    for (valid_segments.items, 0..) |segment, i| {
        const child = children.items[i];

        // Pump input
        if (segment.input_redirection) |in_file| {
            const file = try std.fs.cwd().openFile(in_file, .{});
            try files_to_close.append(file);
            const thread = try std.Thread.spawn(.{}, pump, .{ file, child.stdin.?, true });
            try threads.append(thread);
        }

        // Pump output
        if (segment.output_redirection) |out_file| {
            const file = try std.fs.cwd().createFile(out_file, .{});
            try files_to_close.append(file);
            const thread = try std.Thread.spawn(.{}, pump, .{ child.stdout.?, file, false });
            try threads.append(thread);
        }

        // Pipe pump ke command berikutnya
        if (i < valid_segments.items.len - 1 and segment.output_redirection == null) {
            const next_segment = valid_segments.items[i + 1];
            if (next_segment.input_redirection == null) {
                const next_child = children.items[i + 1];
                const thread = try std.Thread.spawn(.{}, pump, .{ child.stdout.?, next_child.stdin.?, true });
                try threads.append(thread);
            }
        }
    }

    // Tutup child.stdin di dalam thread pump untuk mencegah deadlock pada command (misal 'sed') yang menunggu EOF.

    // Tunggu threads selesai
    for (threads.items) |thread| {
        thread.join();
    }

    // Set `child.stdin` dan `child.stdout` ke null untuk menghindari double close di `wait()`.
    for (children.items) |child| {
        if (child.stdin) |*stdin| {
            // Hindari double-free panic dengan mengatur stdin menjadi null jika sudah ditutup oleh thread pump.
            _ = stdin;
            child.stdin = null;
        }
        if (child.stdout) |*stdout| {
            _ = stdout;
            child.stdout = null;
        }
    }

    // Tunggu semua children selesai
    for (children.items) |child| {
        _ = try child.wait();
    }
}
