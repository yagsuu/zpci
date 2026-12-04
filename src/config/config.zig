//! Configuration-space access.

const core = @import("core");

const Sbdf = core.Sbdf;
const Offset = core.Offset;

pub const ConfigSpace = struct {
    context: *anyopaque,
    vtable: *const VTable,

    pub const Error = error{
        OutOfBounds,
        UnsupportedAccessWidth,
        UnalignedAccess,
    };

    /// Backends preserve requested widths and configuration transaction order,
    /// including dependent accesses across SBDFs in one ordering domain.
    /// Callers serialize compound operations; device completion is separate.
    pub const VTable = struct {
        read8: *const fn (context: *anyopaque, sbdf: Sbdf, offset: usize) Error!u8,
        read16: *const fn (context: *anyopaque, sbdf: Sbdf, offset: usize) Error!u16,
        read32: *const fn (context: *anyopaque, sbdf: Sbdf, offset: usize) Error!u32,
        write8: *const fn (context: *anyopaque, sbdf: Sbdf, offset: usize, value: u8) Error!void,
        write16: *const fn (context: *anyopaque, sbdf: Sbdf, offset: usize, value: u16) Error!void,
        write32: *const fn (context: *anyopaque, sbdf: Sbdf, offset: usize, value: u32) Error!void,
    };

    pub fn from(context: *anyopaque, vtable: *const VTable) ConfigSpace {
        return .{
            .context = context,
            .vtable = vtable,
        };
    }

    pub fn read(self: ConfigSpace, comptime T: type, sbdf: Sbdf, offset: Offset(T)) Error!T {
        return switch (T) {
            u8 => self.vtable.read8(self.context, sbdf, offset.raw()),
            u16 => self.vtable.read16(self.context, sbdf, offset.raw()),
            u32 => self.vtable.read32(self.context, sbdf, offset.raw()),
            else => unreachable,
        };
    }

    pub fn write(self: ConfigSpace, comptime T: type, sbdf: Sbdf, offset: Offset(T), value: T) Error!void {
        return switch (T) {
            u8 => self.vtable.write8(self.context, sbdf, offset.raw(), value),
            u16 => self.vtable.write16(self.context, sbdf, offset.raw(), value),
            u32 => self.vtable.write32(self.context, sbdf, offset.raw(), value),
            else => unreachable,
        };
    }
};

pub const unit = struct {
    const std = @import("std");

    const testing = std.testing;

    const pcie_window_size = core.config.extended_size;

    const ConfigError = ConfigSpace.Error;

    const ConfigBackend = struct {
        bytes: [pcie_window_size]u8 = @splat(0),

        fn config(self: *ConfigBackend) ConfigSpace {
            return ConfigSpace.from(@ptrCast(self), &vtable);
        }

        const vtable: ConfigSpace.VTable = .{
            .read8 = read8,
            .read16 = read16,
            .read32 = read32Unsupported,
            .write8 = write8,
            .write16 = write16,
            .write32 = write32Unsupported,
        };

        fn read8(context: *anyopaque, _: Sbdf, offset: usize) ConfigError!u8 {
            const self: *ConfigBackend = @ptrCast(@alignCast(context));
            return self.bytes[offset];
        }

        fn read16(context: *anyopaque, _: Sbdf, offset: usize) ConfigError!u16 {
            const self: *ConfigBackend = @ptrCast(@alignCast(context));
            return std.mem.readInt(u16, self.bytes[offset..][0..@sizeOf(u16)], .little);
        }

        fn read32Unsupported(_: *anyopaque, _: Sbdf, _: usize) ConfigError!u32 {
            return error.UnsupportedAccessWidth;
        }

        fn write8(context: *anyopaque, _: Sbdf, offset: usize, value: u8) ConfigError!void {
            const self: *ConfigBackend = @ptrCast(@alignCast(context));
            self.bytes[offset] = value;
        }

        fn write16(context: *anyopaque, _: Sbdf, offset: usize, value: u16) ConfigError!void {
            const self: *ConfigBackend = @ptrCast(@alignCast(context));
            std.mem.writeInt(u16, self.bytes[offset..][0..@sizeOf(u16)], value, .little);
        }

        fn write32Unsupported(_: *anyopaque, _: Sbdf, _: usize, _: u32) ConfigError!void {
            return error.UnsupportedAccessWidth;
        }
    };

    test "unsupported-width writes leave storage unchanged" {
        var backend = ConfigBackend{ .bytes = @splat(0x5A) };
        const config = backend.config();
        const sbdf = Sbdf.from(.from(0), 0, 0, 0);
        const before = backend.bytes;
        const offset = Offset(u32).from(0x10);

        try testing.expectError(error.UnsupportedAccessWidth, config.write(u32, sbdf, offset, 0xDEAD_BEEF));
        try testing.expectEqualSlices(u8, &before, &backend.bytes);
    }

    test "backend UnsupportedAccessWidth propagates for valid offsets" {
        var backend = ConfigBackend{};
        const config = backend.config();
        const sbdf = Sbdf.from(.from(0), 0, 0, 0);
        const dword = Offset(u32).from(0x10);
        const byte = Offset(u8).from(0);
        const word = Offset(u16).from(2);

        try testing.expectError(error.UnsupportedAccessWidth, config.read(u32, sbdf, dword));
        try testing.expectError(error.UnsupportedAccessWidth, config.write(u32, sbdf, dword, 0));

        try config.write(u8, sbdf, byte, 0x42);
        try config.write(u16, sbdf, word, 0xBEEF);

        try testing.expectEqual(@as(u8, 0x42), try config.read(u8, sbdf, byte));
        try testing.expectEqual(@as(u16, 0xBEEF), try config.read(u16, sbdf, word));
    }
};
