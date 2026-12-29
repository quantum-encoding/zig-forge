//! Forces analysis of the whole stack for the freestanding targets (build.zig).
const usb = @import("root.zig");

comptime {
    _ = &usb.Host.init;
    _ = &usb.Host.deinit;
    _ = &usb.Host.poll;
    _ = &usb.xhci.Controller.init;
    _ = &usb.xhci.Controller.deinit;
    _ = &usb.xhci.Controller.controller;
    _ = &usb.Host.setLeds;
    _ = &usb.Host.submitDisk;
    _ = &usb.descriptor.Bos.parse;
    _ = &usb.descriptor.Bos.capability;
    _ = &usb.net_frames.addressFromText;
    _ = &usb.net_frames.ecm.Function.parse;
    _ = &usb.net_frames.ecm.frame;
    _ = &usb.net_frames.ecm.news;
    _ = &usb.net_frames.rndis.answer;
    _ = &usb.net_frames.rndis.Frames.next;
    _ = &usb.Mmio.direct;
}
