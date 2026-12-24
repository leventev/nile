const core = @import("core");

pub fn syscall(
    num: core.SyscallNumber,
    args: anytype,
) core.SyscallResult {
    if (args.len > 7) @compileError("Too many arguments");

    var return_value_0: i64 = undefined;
    var return_value_1: i64 = undefined;
    switch (args.len) {
        0 => asm volatile ("ecall"
            : [return_value_0] "={a0}" (return_value_0),
              [return_value_1] "={a1}" (return_value_1),
            : [syscall_num] "{a0}" (num),
        ),

        1 => asm volatile ("ecall"
            : [return_value_0] "={a0}" (return_value_0),
              [return_value_1] "={a1}" (return_value_1),
            : [syscall_num] "{a0}" (num),
              [arg0] "{a1}" (args[0]),
        ),
        2 => asm volatile ("ecall"
            : [return_value_0] "={a0}" (return_value_0),
              [return_value_1] "={a1}" (return_value_1),
            : [syscall_num] "{a0}" (num),
              [arg0] "{a1}" (args[0]),
              [arg1] "{a2}" (args[1]),
        ),
        3 => asm volatile ("ecall"
            : [return_value_0] "={a0}" (return_value_0),
              [return_value_1] "={a1}" (return_value_1),
            : [syscall_num] "{a0}" (num),
              [arg0] "{a1}" (args[0]),
              [arg1] "{a2}" (args[1]),
              [arg2] "{a3}" (args[2]),
        ),
        4 => asm volatile ("ecall"
            : [return_value_0] "={a0}" (return_value_0),
              [return_value_1] "={a1}" (return_value_1),
            : [syscall_num] "{a0}" (num),
              [arg0] "{a1}" (args[0]),
              [arg1] "{a2}" (args[1]),
              [arg2] "{a3}" (args[2]),
              [arg3] "{a4}" (args[3]),
        ),
        5 => asm volatile ("ecall"
            : [return_value_0] "={a0}" (return_value_0),
              [return_value_1] "={a1}" (return_value_1),
            : [syscall_num] "{a0}" (num),
              [arg0] "{a1}" (args[0]),
              [arg1] "{a2}" (args[1]),
              [arg2] "{a3}" (args[2]),
              [arg3] "{a4}" (args[3]),
              [arg4] "{a5}" (args[4]),
        ),
        6 => asm volatile ("ecall"
            : [return_value_0] "={a0}" (return_value_0),
              [return_value_1] "={a1}" (return_value_1),
            : [syscall_num] "{a0}" (num),
              [arg0] "{a1}" (args[0]),
              [arg1] "{a2}" (args[1]),
              [arg2] "{a3}" (args[2]),
              [arg3] "{a4}" (args[3]),
              [arg4] "{a5}" (args[4]),
              [arg5] "{a6}" (args[5]),
        ),
        7 => asm volatile ("ecall"
            : [return_value_0] "={a0}" (return_value_0),
              [return_value_1] "={a1}" (return_value_1),
            : [syscall_num] "{a0}" (num),
              [arg0] "{a1}" (args[0]),
              [arg1] "{a2}" (args[1]),
              [arg2] "{a3}" (args[2]),
              [arg3] "{a4}" (args[3]),
              [arg4] "{a5}" (args[4]),
              [arg5] "{a6}" (args[5]),
              [arg6] "{a7}" (args[6]),
        ),
        else => @compileError("Too many arguments"),
    }

    return @bitCast(return_value_0);
}

pub fn sysExit(exit_code: i64) noreturn {
    _ = syscall(.exit, .{@as(u64, @bitCast(exit_code))});
    unreachable;
}

pub fn sysOpenat(dirfd: i64, path: []const u8, flags: u64, mode: u64) core.SyscallResult {
    return syscall(.openat, .{
        @as(u64, @bitCast(dirfd)),
        @intFromPtr(path.ptr),
        path.len,
        flags,
        mode,
    });
}

pub fn sysClose(fd: u32) core.SyscallResult {
    return syscall(.close, .{fd});
}

pub fn sysRead(fd: u32, buff: []u8) core.SyscallResult {
    return syscall(.read, .{ fd, @intFromPtr(buff.ptr), buff.len });
}

pub fn sysWrite(fd: u32, buff: []const u8) core.SyscallResult {
    return syscall(.write, .{ fd, @intFromPtr(buff.ptr), buff.len });
}

pub fn sysSpawn(executable_fd: u32, flags: u64) core.SyscallResult {
    return syscall(.spawn, .{ executable_fd, flags });
}
