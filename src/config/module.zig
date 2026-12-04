const config = @import("config.zig");
const ecam = @import("ecam.zig");
const function = @import("function.zig");
const pio = @import("pio.zig");
const segment = @import("segment.zig");

pub const ConfigSpace = config.ConfigSpace;

pub const Function = function.Function;

pub const Ecam = ecam.Ecam;
pub const Segment = segment.Segment;

pub const Pio = pio.Pio;

test {
    _ = config.unit;
    _ = ecam.unit;
    _ = function.unit;
    _ = pio.unit;
    _ = segment.unit;
}
