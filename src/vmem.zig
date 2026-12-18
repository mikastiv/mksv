const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const os = builtin.os.tag;
const page_size_min = std.heap.page_size_min;
const Alignment = std.mem.Alignment;

pub fn reserve(size: usize) ![]align(page_size_min) u8 {
    assert(size > 0);

    const granularity = allocationGranularity();
    assert(std.mem.isAligned(size, granularity));

    const rounded_size = std.mem.alignForward(usize, size, granularity);
    switch (os) {
        .linux => {
            return try std.posix.mmap(null, rounded_size, .{}, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
        },
        else => @compileError("unimplemented"),
    }
}

pub fn commit(memory: []align(page_size_min) u8) !void {
    switch (os) {
        .linux => {
            const result = std.os.linux.mprotect(memory.ptr, memory.len, .{ .READ = true, .WRITE = true });
            if (result != 0) {
                const err = std.posix.errno(result);
                return switch (err) {
                    .ACCES => error.AccessDenied,
                    .INVAL => error.InvalidParameters,
                    .NOMEM => error.OutOfMemory,
                    else => std.posix.unexpectedErrno(err),
                };
            }
        },
        else => @compileError("unimplemented"),
    }
}

pub fn decommit(memory: []align(page_size_min) u8) !void {
    switch (os) {
        .linux => {
            _ = try std.posix.mmap(memory.ptr, memory.len, .{}, .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .FIXED = true }, -1, 0);
        },
        else => @compileError("unimplemented"),
    }
}

pub fn release(memory: []align(page_size_min) u8) void {
    switch (os) {
        .linux => std.posix.munmap(memory),
        else => @compileError("unimplemented"),
    }
}

pub fn allocationGranularity() usize {
    switch (os) {
        .linux => {
            return std.heap.pageSize();
        },
        else => @compileError("unimplemented"),
    }
}

/// Fixed memory space arena that grows in place by committing memory
pub const FixedArenaAllocator = struct {
    memory: []align(page_size_min) u8,
    allocated: usize,
    committed: usize,

    pub fn init(max_size: usize) !FixedArenaAllocator {
        const memory = try reserve(max_size);
        return .{
            .memory = memory,
            .allocated = 0,
            .committed = 0,
        };
    }

    pub fn deinit(self: *const FixedArenaAllocator) void {
        release(self.memory);
    }

    /// Releases memory after marker, rounded up to page boundary
    pub fn releaseMemory(self: *FixedArenaAllocator, marker: usize) !void {
        const size = std.mem.alignForward(usize, marker, std.heap.pageSize());
        if (size == self.committed) return;

        assert(size < self.memory.len);
        assert(size < self.committed);
        assert(self.committed > 0);

        try decommit(@alignCast(self.memory[size..self.committed]));
        self.allocated = @min(self.allocated, size);
        self.committed = size;
    }

    pub fn getMarker(self: *const FixedArenaAllocator) usize {
        return self.allocated;
    }

    /// Frees memory allocated after marker
    pub fn freeMarker(self: *FixedArenaAllocator, marker: usize) void {
        assert(marker <= self.allocated);

        self.allocated = marker;
    }

    /// Ensures size memory is committed
    pub fn ensureCommitted(self: *FixedArenaAllocator, size: usize) !void {
        if (size > self.memory.len) return error.OutOfMemory;

        if (size > self.committed) {
            const next_committed = std.mem.alignForward(usize, size, std.heap.pageSize());
            try commit(@alignCast(self.memory[self.committed..next_committed]));
            self.committed = next_committed;
        }
    }

    pub fn allocator(self: *FixedArenaAllocator) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = alloc,
                .resize = resize,
                .remap = remap,
                .free = free,
            },
        };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ret_addr: usize) ?[*]u8 {
        _ = ret_addr;

        assert(len > 0);

        const self: *FixedArenaAllocator = @ptrCast(@alignCast(ctx));

        const addr: usize = @intFromPtr(self.memory.ptr);
        const base = alignment.forward(addr + self.allocated) - addr;
        const end = base + len;

        if (end > self.memory.len) return null;

        self.ensureCommitted(end) catch return null;

        self.allocated = end;

        return self.memory.ptr + base;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) bool {
        _ = ret_addr;

        if (memory.len == new_len) return true;

        assert(memory.len > 0);
        assert(alignment.check(@intFromPtr(memory.ptr)));

        const self: *FixedArenaAllocator = @ptrCast(@alignCast(ctx));

        if (self.memory.ptr + self.allocated != memory.ptr + memory.len) return false;

        const start = self.allocated - memory.len;
        const end = start + new_len;

        if (end > self.memory.len) return false;

        self.ensureCommitted(end) catch return false;

        self.allocated = end;

        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        return if (resize(ctx, memory, alignment, new_len, ret_addr)) memory.ptr else null;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: Alignment, ret_addr: usize) void {
        _ = alignment;
        _ = ret_addr;

        assert(memory.len > 0);

        const self: *FixedArenaAllocator = @ptrCast(@alignCast(ctx));

        if (self.memory.ptr + self.allocated != memory.ptr + memory.len) return;

        self.allocated -= memory.len;
    }
};

/// Ring buffer with two memory mapped views to the same memory
pub const RingBuffer = struct {
    data: []align(page_size_min) u8,
    size: usize,
    read_index: usize,
    write_index: usize,

    pub fn init(minimum_size: usize) !RingBuffer {
        assert(minimum_size > 0);

        const granularity = allocationGranularity();
        const size = std.mem.alignForward(usize, minimum_size, granularity);

        switch (os) {
            .linux => {
                const fd = try std.posix.memfd_create("ring_buffer", 0);
                defer _ = std.os.linux.close(fd);

                const result = std.os.linux.ftruncate(fd, @intCast(size));
                if (result != 0) {
                    const err = std.posix.errno(result);
                    return switch (err) {
                        .INTR => error.Interrupted,
                        .INVAL, .FBIG => error.InvalidParameter,
                        .IO => error.Io,
                        else => std.posix.unexpectedErrno(err),
                    };
                }

                const memory = try reserve(size * 2);
                errdefer release(memory);

                _ = try std.posix.mmap(memory.ptr, size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED, .FIXED = true }, fd, 0);
                _ = try std.posix.mmap(@alignCast(memory.ptr + size), size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED, .FIXED = true }, fd, 0);

                return .{
                    .data = memory,
                    .size = size,
                    .read_index = 0,
                    .write_index = 0,
                };
            },
            else => @compileError("unimplemented"),
        }
    }

    pub fn deinit(self: *const RingBuffer) void {
        release(self.data);
    }

    pub fn len(self: *const RingBuffer) usize {
        return self.write_index - self.read_index;
    }

    pub fn available(self: *const RingBuffer) usize {
        return self.size - self.len();
    }

    pub fn read(self: *RingBuffer, dst: []u8) !void {
        if (dst.len > self.len()) return error.ReadLengthTooLarge;

        @memcpy(dst, self.data[self.read_index..][0..dst.len]);
        self.read_index += dst.len;

        if (self.read_index >= self.size) {
            self.read_index -= self.size;
            self.write_index -= self.size;
        }
    }

    pub fn readStruct(self: *RingBuffer, comptime T: type) !T {
        var dst: T = undefined;
        try self.read(std.mem.asBytes(&dst));
        return dst;
    }

    pub fn write(self: *RingBuffer, data: []const u8) !void {
        if (data.len > self.available()) return error.WriteLengthTooLarge;

        @memcpy(self.data[self.write_index..][0..data.len], data);
        self.write_index += data.len;
    }

    pub fn writeStruct(self: *RingBuffer, comptime T: type, data: T) !void {
        try self.write(std.mem.asBytes(&data));
    }
};

test "ring buffer" {
    var rb: RingBuffer = try .init(512);
    defer rb.deinit();

    const data = "Hello World!";
    try rb.write(data);

    try std.testing.expect(std.mem.eql(u8, rb.data[0..12], rb.data[std.heap.pageSize()..][0..12]));

    var result: [64]u8 = undefined;
    try std.testing.expectError(error.ReadLengthTooLarge, rb.read(&result));
    try rb.read(result[0..12]);

    try std.testing.expect(std.mem.eql(u8, data, result[0..12]));

    try std.testing.expectError(error.ReadLengthTooLarge, rb.read(&result));

    const big_buffer = try std.testing.allocator.alloc(u8, std.heap.pageSize() + 1);
    defer std.testing.allocator.free(big_buffer);
    try std.testing.expectError(error.WriteLengthTooLarge, rb.write(big_buffer));
}
