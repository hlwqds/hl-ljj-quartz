const std = @import("std");
const dns = @import("dns.zig");
pub fn main() !void {
    const hx = "123481800001000200000000076578616d706c6503636f6d0000010001c00c00010001000000ea0004ac4293f3c00c00010001000000ea00046814179a";
    var buf: [128]u8 = undefined;
    var n: usize = 0;
    var i: usize = 0;
    while (i < hx.len) : (i += 2) {
        buf[n] = try std.fmt.parseInt(u8, hx[i .. i + 2], 16);
        n += 1;
    }
    var name: [255]u8 = undefined;
    const a = try dns.findAnswer(buf[0..n], 0x1234, &name);
    std.debug.print("addr={d}.{d}.{d}.{d} ttl={d}\n", .{ a.addr[0], a.addr[1], a.addr[2], a.addr[3], a.ttl });
}
