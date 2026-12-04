const pci = @import("pci");

const ConfigSpace = pci.config.ConfigSpace;
const Sbdf = pci.core.Sbdf;

export fn configRawOffset(config: *const ConfigSpace) void {
    _ = config.read(u32, Sbdf.from(.from(0), 0, 0, 0), 0) catch return;
}
