//! ECAM configuration-space backend.

const std = @import("std");

const stdx = @import("stdx");

const configuration = @import("config.zig");
const segment = @import("segment.zig");
const core = @import("core");

const ConfigSpace = configuration.ConfigSpace;
const ConfigError = ConfigSpace.Error;

const Segment = segment.Segment;
const Sbdf = core.Sbdf;
const VirtAddr = stdx.addr.VirtAddr;

/// Access supplies ordered native-width load/store methods; ECAM converts PCI byte order.
/// Access owns platform ordering requirements; the caller supplies suitable mappings.
pub fn Ecam(comptime Access: type) type {
    return struct {
        regions: []const Region,
        access: Access,

        const Self = @This();

        pub const Region = struct {
            segment: Segment,
            base: VirtAddr,
        };

        pub const Error = error{
            NoRegions,
            InvalidBusRange,
            DuplicateSegment,
        };

        pub fn tryFrom(regions: []const Region, access: Access) Error!Self {
            if (regions.len == 0) {
                return error.NoRegions;
            }

            for (regions, 0..) |region, index| {
                if (!region.segment.buses.isValid()) {
                    return error.InvalidBusRange;
                }

                for (regions[0..index]) |previous| {
                    if (previous.segment.segment == region.segment.segment) {
                        return error.DuplicateSegment;
                    }
                }
            }

            return .{ .regions = regions, .access = access };
        }

        pub fn config(self: *Self) ConfigSpace {
            return ConfigSpace.from(@ptrCast(self), &vtable);
        }

        pub fn find(self: Self, sbdf: Sbdf) ?*const Region {
            for (self.regions) |*region| {
                if (region.segment.segment == sbdf.segment) {
                    return region;
                }
            }

            return null;
        }

        const vtable: ConfigSpace.VTable = .{
            .read8 = read8,
            .read16 = read16,
            .read32 = read32,
            .write8 = write8,
            .write16 = write16,
            .write32 = write32,
        };

        fn read8(context: *anyopaque, sbdf: Sbdf, offset: usize) ConfigError!u8 {
            const self: *Self = @ptrCast(@alignCast(context));
            const value = try self.access.load(u8, try self.address(sbdf, offset));
            return std.mem.littleToNative(u8, value);
        }

        fn read16(context: *anyopaque, sbdf: Sbdf, offset: usize) ConfigError!u16 {
            const self: *Self = @ptrCast(@alignCast(context));
            const value = try self.access.load(u16, try self.address(sbdf, offset));
            return std.mem.littleToNative(u16, value);
        }

        fn read32(context: *anyopaque, sbdf: Sbdf, offset: usize) ConfigError!u32 {
            const self: *Self = @ptrCast(@alignCast(context));
            const value = try self.access.load(u32, try self.address(sbdf, offset));
            return std.mem.littleToNative(u32, value);
        }

        fn write8(context: *anyopaque, sbdf: Sbdf, offset: usize, value: u8) ConfigError!void {
            const self: *Self = @ptrCast(@alignCast(context));
            try self.access.store(u8, try self.address(sbdf, offset), std.mem.nativeToLittle(u8, value));
        }

        fn write16(context: *anyopaque, sbdf: Sbdf, offset: usize, value: u16) ConfigError!void {
            const self: *Self = @ptrCast(@alignCast(context));
            try self.access.store(u16, try self.address(sbdf, offset), std.mem.nativeToLittle(u16, value));
        }

        fn write32(context: *anyopaque, sbdf: Sbdf, offset: usize, value: u32) ConfigError!void {
            const self: *Self = @ptrCast(@alignCast(context));
            try self.access.store(u32, try self.address(sbdf, offset), std.mem.nativeToLittle(u32, value));
        }

        fn address(self: *Self, sbdf: Sbdf, offset: usize) ConfigError!VirtAddr {
            const region = self.find(sbdf) orelse return error.OutOfBounds;
            if (!region.segment.contains(sbdf)) {
                return error.OutOfBounds;
            }

            const register: u12 = @truncate(offset);
            const byte_offset = (@as(u32, sbdf.bdf.bus - region.segment.buses.start) << 20) |
                (@as(u32, sbdf.bdf.device) << 15) |
                (@as(u32, sbdf.bdf.function) << 12) |
                @as(u32, register);

            return region.base.add(@intCast(byte_offset)) catch return error.OutOfBounds;
        }
    };
}

pub const unit = struct {
    const testing = std.testing;

    const ecam_len = 6 * 1024 * 1024;

    const Offset = core.Offset;
    const TestEcam = Ecam(RamAccess);

    const RamAccess = struct {
        pub fn load(_: *RamAccess, comptime T: type, address: VirtAddr) ConfigError!T {
            const ptr: *const T = @ptrFromInt(address.raw());
            return ptr.*;
        }

        pub fn store(_: *RamAccess, comptime T: type, address: VirtAddr, value: T) ConfigError!void {
            const ptr: *T = @ptrFromInt(address.raw());
            ptr.* = value;
        }
    };

    const Operation = struct {
        address: usize,
        width: usize,
        write: bool,
        value: u32,
    };

    const AccessState = struct {
        operations: [6]Operation = undefined,
        len: usize = 0,
        fail_load: bool = false,
        fail_store: bool = false,
    };

    const TrackedAccess = struct {
        state: *AccessState,

        pub fn load(self: *TrackedAccess, comptime T: type, address: VirtAddr) ConfigError!T {
            if (self.state.fail_load) {
                return error.UnsupportedAccessWidth;
            }

            const ptr: *const T = @ptrFromInt(address.raw());
            const value = ptr.*;
            self.record(T, address, false, value);
            return value;
        }

        pub fn store(self: *TrackedAccess, comptime T: type, address: VirtAddr, value: T) ConfigError!void {
            if (self.state.fail_store) {
                return error.UnsupportedAccessWidth;
            }

            const ptr: *T = @ptrFromInt(address.raw());
            ptr.* = value;
            self.record(T, address, true, value);
        }

        fn record(self: *TrackedAccess, comptime T: type, address: VirtAddr, write: bool, value: T) void {
            self.state.operations[self.state.len] = .{
                .address = address.raw(),
                .width = @sizeOf(T),
                .write = write,
                .value = value,
            };
            self.state.len += 1;
        }
    };

    test "Ecam.tryFrom rejects empty invalid and duplicate region tables" {
        const base = VirtAddr.from(0x3000);
        const empty: [0]TestEcam.Region = .{};

        try testing.expectError(error.NoRegions, TestEcam.tryFrom(&empty, .{}));

        const invalid = [_]TestEcam.Region{.{
            .segment = .{ .segment = .from(1), .buses = .{ .start = 2, .end = 1 } },
            .base = base,
        }};

        try testing.expectError(error.InvalidBusRange, TestEcam.tryFrom(&invalid, .{}));

        const duplicate = [_]TestEcam.Region{
            .{ .segment = .{ .segment = .from(2), .buses = .of(0, 3) }, .base = base },
            .{ .segment = .{ .segment = .from(2), .buses = .of(4, 7) }, .base = base },
        };

        try testing.expectError(error.DuplicateSegment, TestEcam.tryFrom(&duplicate, .{}));
    }

    test "Ecam.find matches segment id without applying bus containment" {
        const base = VirtAddr.from(0x4000);
        const regions = [_]TestEcam.Region{
            .{ .segment = .{ .segment = .from(3), .buses = .of(0x20, 0x2F) }, .base = base },
            .{ .segment = .{ .segment = .from(4), .buses = .of(0x00, 0x0F) }, .base = base },
        };
        const ecam = try TestEcam.tryFrom(&regions, .{});

        const outside_bus = ecam.find(Sbdf.from(.from(3), 0x10, 0, 0)) orelse return error.TestUnexpectedResult;

        try testing.expect(outside_bus.segment.segment == core.SegmentId.from(3));
        try testing.expectEqual(@as(u8, 0x20), outside_bus.segment.buses.start);
        try testing.expectEqual(@as(?*const TestEcam.Region, null), ecam.find(Sbdf.from(.from(5), 0x20, 0, 0)));
    }

    test "ConfigSpace accesses use bus-relative ECAM addresses for nonzero range starts" {
        const backing = try testing.allocator.alignedAlloc(u8, .fromByteUnits(@alignOf(u32)), ecam_len);
        defer testing.allocator.free(backing);
        @memset(backing, 0);

        const start: u8 = 4;
        const sbdf = Sbdf.from(.from(9), 5, 2, 3);
        const window = ecamWindowOffset(sbdf, start);
        const regions = [_]TestEcam.Region{.{
            .segment = .{ .segment = .from(9), .buses = .of(start, 8) },
            .base = backingBase(backing),
        }};
        var ecam = try TestEcam.tryFrom(&regions, .{});
        const config = ecam.config();

        try config.write(u8, sbdf, Offset(u8).from(0x24), 0x5A);

        try testing.expectEqual(@as(u8, 0x5A), backing[window + 0x24]);

        try config.write(u16, sbdf, Offset(u16).from(0x26), 0xBEEF);

        try testing.expectEqualSlices(u8, &.{ 0xEF, 0xBE }, backing[window + 0x26 .. window + 0x28]);

        try config.write(u32, sbdf, Offset(u32).from(0x28), 0xCAFE_BABE);

        try testing.expectEqualSlices(u8, &.{ 0xBE, 0xBA, 0xFE, 0xCA }, backing[window + 0x28 .. window + 0x2C]);

        @memset(backing, 0);
        backing[window + 0x30] = 0xA5;
        backing[window + 0x32] = 0x34;
        backing[window + 0x33] = 0x12;
        backing[window + 0x34] = 0x78;
        backing[window + 0x35] = 0x56;
        backing[window + 0x36] = 0x34;
        backing[window + 0x37] = 0x12;

        try testing.expectEqual(@as(u8, 0xA5), try config.read(u8, sbdf, Offset(u8).from(0x30)));
        try testing.expectEqual(@as(u16, 0x1234), try config.read(u16, sbdf, Offset(u16).from(0x32)));
        try testing.expectEqual(@as(u32, 0x1234_5678), try config.read(u32, sbdf, Offset(u32).from(0x34)));

        var last_bus_backing: [core.config.extended_size]u8 align(4) = @splat(0);
        const last_bus_regions = [_]TestEcam.Region{.{
            .segment = .{ .segment = .from(9), .buses = .of(0xFF, 0xFF) },
            .base = backingBase(&last_bus_backing),
        }};
        const last_sbdf = Sbdf.from(.from(9), 0xFF, 0, 0);

        try testing.expect(last_bus_regions[0].segment.contains(last_sbdf));
        try testing.expect(!last_bus_regions[0].segment.contains(Sbdf.from(.from(9), 0xFE, 0, 0)));

        var last_bus_ecam = try TestEcam.tryFrom(&last_bus_regions, .{});
        const last_bus_config = last_bus_ecam.config();
        const last_offset = Offset(u32).from(0xFFC);

        try last_bus_config.write(u32, last_sbdf, last_offset, 0x1234_5678);

        try testing.expectEqualSlices(u8, &.{ 0x78, 0x56, 0x34, 0x12 }, last_bus_backing[0xFFC..]);
        try testing.expectEqual(@as(u32, 0x1234_5678), try last_bus_config.read(u32, last_sbdf, last_offset));
    }

    test "ConfigSpace reports OutOfBounds for unknown segments and buses outside the matched segment" {
        var backing: [core.config.extended_size]u8 align(4) = @splat(0);
        const regions = [_]TestEcam.Region{.{
            .segment = .{ .segment = .from(1), .buses = .of(0x10, 0x1F) },
            .base = backingBase(&backing),
        }};
        var ecam = try TestEcam.tryFrom(&regions, .{});
        const config = ecam.config();

        const byte = Offset(u8).from(0);
        const word = Offset(u16).from(0);
        const dword = Offset(u32).from(0);

        try testing.expectError(error.OutOfBounds, config.read(u8, Sbdf.from(.from(2), 0x10, 0, 0), byte));
        try testing.expectError(error.OutOfBounds, config.read(u32, Sbdf.from(.from(1), 0x20, 0, 0), dword));
        try testing.expectError(error.OutOfBounds, config.write(u16, Sbdf.from(.from(1), 0x0F, 0, 0), word, 0xFFFF));
    }

    test "stateful access preserves register widths addresses and invocation order" {
        var bytes: [core.config.extended_size]u8 align(4) = @splat(0);
        const StatefulEcam = Ecam(TrackedAccess);
        const regions = [_]StatefulEcam.Region{.{
            .segment = .{ .segment = .from(0), .buses = .of(0, 0) },
            .base = backingBase(&bytes),
        }};
        var state: AccessState = .{};
        var ecam = try StatefulEcam.tryFrom(&regions, .{ .state = &state });
        const config = ecam.config();
        const sbdf = Sbdf.from(.from(0), 0, 0, 0);

        try config.write(u8, sbdf, Offset(u8).from(0x10), 0xA5);
        try config.write(u16, sbdf, Offset(u16).from(0x12), 0x1234);
        try config.write(u32, sbdf, Offset(u32).from(0x14), 0x89AB_CDEF);

        try testing.expectEqual(@as(u8, 0xA5), try config.read(u8, sbdf, Offset(u8).from(0x10)));
        try testing.expectEqual(@as(u16, 0x1234), try config.read(u16, sbdf, Offset(u16).from(0x12)));
        try testing.expectEqual(@as(u32, 0x89AB_CDEF), try config.read(u32, sbdf, Offset(u32).from(0x14)));
        try testing.expectEqualSlices(u8, &.{ 0xA5, 0, 0x34, 0x12, 0xEF, 0xCD, 0xAB, 0x89 }, bytes[0x10..0x18]);

        const base = @intFromPtr(&bytes);
        const expected = [_]Operation{
            .{ .address = base + 0x10, .width = 1, .write = true, .value = 0xA5 },
            .{ .address = base + 0x12, .width = 2, .write = true, .value = std.mem.nativeToLittle(u16, 0x1234) },
            .{ .address = base + 0x14, .width = 4, .write = true, .value = std.mem.nativeToLittle(u32, 0x89AB_CDEF) },
            .{ .address = base + 0x10, .width = 1, .write = false, .value = 0xA5 },
            .{ .address = base + 0x12, .width = 2, .write = false, .value = std.mem.nativeToLittle(u16, 0x1234) },
            .{ .address = base + 0x14, .width = 4, .write = false, .value = std.mem.nativeToLittle(u32, 0x89AB_CDEF) },
        };
        try testing.expectEqualDeep(expected, state.operations);
        try testing.expectEqual(expected.len, state.len);
    }

    test "access errors propagate at every width without additional accesses" {
        var bytes: [core.config.extended_size]u8 align(4) = @splat(0x5A);
        const before = bytes;
        const StatefulEcam = Ecam(TrackedAccess);
        const regions = [_]StatefulEcam.Region{.{
            .segment = .{ .segment = .from(0), .buses = .of(0, 0) },
            .base = backingBase(&bytes),
        }};
        var state: AccessState = .{ .fail_load = true, .fail_store = true };
        var ecam = try StatefulEcam.tryFrom(&regions, .{ .state = &state });
        const config = ecam.config();
        const sbdf = Sbdf.from(.from(0), 0, 0, 0);

        inline for (.{ u8, u16, u32 }) |T| {
            try testing.expectError(error.UnsupportedAccessWidth, config.read(T, sbdf, Offset(T).from(0x10)));
            try testing.expectError(error.UnsupportedAccessWidth, config.write(T, sbdf, Offset(T).from(0x10), 0));
        }

        try testing.expectEqualSlices(u8, &before, &bytes);
        try testing.expectEqual(@as(usize, 0), state.len);
    }

    test "coverage and address overflow reject accesses before platform code" {
        const StatefulEcam = Ecam(TrackedAccess);
        const regions = [_]StatefulEcam.Region{.{
            .segment = .{ .segment = .from(0), .buses = .of(0, 0) },
            .base = VirtAddr.from(std.math.maxInt(usize) - 3),
        }};
        var state: AccessState = .{};
        var ecam = try StatefulEcam.tryFrom(&regions, .{ .state = &state });
        const config = ecam.config();
        const dword = Offset(u32).from(0x10);

        try testing.expectError(error.OutOfBounds, config.read(u32, Sbdf.from(.from(0), 0, 0, 0), dword));
        try testing.expectError(error.OutOfBounds, config.write(u32, Sbdf.from(.from(0), 0, 0, 0), dword, 0));
        try testing.expectError(error.OutOfBounds, config.read(u32, Sbdf.from(.from(1), 0, 0, 0), dword));
        try testing.expectError(error.OutOfBounds, config.write(u32, Sbdf.from(.from(0), 1, 0, 0), dword, 0));
        try testing.expectEqual(@as(usize, 0), state.len);
    }

    fn backingBase(bytes: []u8) VirtAddr {
        return VirtAddr.from(@intFromPtr(bytes.ptr));
    }

    fn ecamWindowOffset(sbdf: Sbdf, start: u8) usize {
        return (@as(usize, sbdf.bdf.bus - start) << 20) |
            (@as(usize, sbdf.bdf.device) << 15) |
            (@as(usize, sbdf.bdf.function) << 12);
    }
};
