//! Forces analysis of the whole stack for the freestanding targets (build.zig).
const usb = @import("root.zig");

comptime {
    _ = &usb.Host.init;
    _ = &usb.Host.deinit;
    _ = &usb.Host.poll;
    _ = &usb.Host.setLeds;
    _ = &usb.Host.submitDisk;
    _ = &usb.descriptor.Bos.parse;
    _ = &usb.descriptor.Bos.capability;
    _ = &usb.Mmio.direct;
}
