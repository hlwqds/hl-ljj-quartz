//! 可信时钟的"取时"半边：从 PIN 认证过的 TLS 通道上取回主机时间。
//!
//! 只做两件事：把响应头攒到 `\r\n\r\n`，解析 `X-Unix-Time: <epoch>`。
//! 时间来源必须是被信任的通道（PIN/锚），而不是待验证的那条连接——顺序在 main 里。

const std = @import("std");

pub const Error = error{ BadHeader, NoTime, TooLarge };

var hdr: [512]u8 = undefined;
var hdr_len: usize = 0;
var done = false;

pub fn reset() void {
    hdr_len = 0;
    done = false;
}

/// 喂一段应用数据；返回解析到的 epoch（只返回一次）。
pub fn onAppData(bytes: []const u8) Error!?u32 {
    if (done) return null;
    const need = @min(bytes.len, hdr.len - hdr_len);
    @memcpy(hdr[hdr_len..][0..need], bytes[0..need]);
    hdr_len += need;
    const term = std.mem.indexOf(u8, hdr[0..hdr_len], "\r\n\r\n") orelse {
        if (hdr_len == hdr.len) return Error.BadHeader;
        return null;
    };
    const head = hdr[0..term];
    if (!std.mem.startsWith(u8, head, "HTTP/1.1 200")) return Error.BadHeader;

    var it = std.mem.splitSequence(u8, head, "\r\n");
    while (it.next()) |line| {
        if (line.len > 11 and std.ascii.eqlIgnoreCase(line[0..11], "x-unix-time")) {
            const v = std.mem.trim(u8, line[11..], " \t:");
            const epoch = std.fmt.parseInt(u32, v, 10) catch return Error.NoTime;
            done = true;
            return epoch;
        }
    }
    return Error.NoTime;
}
