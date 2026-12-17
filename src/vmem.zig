const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const os = builtin.os.tag;
const page_size_min = std.heap.page_size_min;
const Alignment = std.mem.Alignment;

pub fn reserve(size: usize) ![]align(page_size_min) u8 {
    assert(size > 0);

    const granularity = allocationGranularity();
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
                const err = std.os.linux.errno(result);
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
    offset: usize,
    committed: usize,

    pub fn init(max_size: usize) !FixedArenaAllocator {
        const memory = try reserve(max_size);
        return .{
            .memory = memory,
            .offset = 0,
            .committed = 0,
        };
    }

    pub fn deinit(self: *const FixedArenaAllocator) void {
        release(self.memory);
    }

    /// Releases memory after size_to_keep, aligned up to page boundary
    pub fn releaseMemory(self: *FixedArenaAllocator, size_to_keep: usize) !void {
        const size = std.mem.alignForward(usize, size_to_keep, std.heap.pageSize());
        if (size == self.committed) return;

        assert(size < self.memory.len);
        assert(size < self.committed);
        assert(self.committed > 0);

        try decommit(@alignCast(self.memory[size..self.committed]));
        self.offset = @min(self.offset, size);
        self.committed = size;
    }

    /// Resets the arena to offset
    pub fn reset(self: *FixedArenaAllocator, offset: usize) void {
        assert(offset <= self.offset);

        self.offset = offset;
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
        const base = alignment.forward(addr + self.offset) - addr;
        const end = base + len;

        if (end > self.memory.len) return null;

        self.ensureCommitted(end) catch return null;

        self.offset = end;

        return self.memory.ptr + base;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) bool {
        _ = ret_addr;

        assert(memory.len > 0);
        assert(alignment.check(@intFromPtr(memory.ptr)));

        const self: *FixedArenaAllocator = @ptrCast(@alignCast(ctx));

        if (self.memory.ptr + self.offset != memory.ptr + memory.len) return false;

        const start = self.offset - memory.len;
        const end = start + new_len;

        if (end > self.memory.len) return false;

        self.ensureCommitted(end) catch return false;

        self.offset = end;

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

        if (self.memory.ptr + self.offset != memory.ptr + memory.len) return;

        self.offset -= memory.len;
    }
};
