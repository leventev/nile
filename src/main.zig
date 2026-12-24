pub const std = @import("std");
pub const builtin = @import("builtin");
pub const kio = @import("kio.zig");
pub const devicetree = @import("dt/devicetree.zig");
pub const mm = @import("mem/mm.zig");
pub const buddy_allocator = @import("mem/buddy_allocator.zig");
pub const arch = @import("arch/arch.zig");
pub const time = @import("time.zig");
pub const interrupt = @import("interrupt.zig");
pub const config = @import("config.zig");
pub const scheduler = @import("scheduler.zig");
pub const debug = @import("debug.zig");
pub const processes = @import("processes.zig");
pub const slab_allocator = @import("mem/slab_allocator.zig");
pub const cpio = @import("cpio.zig");
pub const vfs = @import("vfs.zig");
pub const Module = @import("Module.zig");
pub const device = @import("device.zig");
pub const framebuffer = @import("framebuffer.zig");
pub const pc_font = @import("pc_font.zig");
pub const kernel_gpa = @import("mem/kernel_gpa.zig");
pub const console = @import("console.zig");
pub const DeviceFilesystem = @import("DeviceFilesystem.zig");
pub const ProcessFilesystem = @import("ProcessFilesystem.zig");
pub const ramfs = @import("ramfs.zig");
pub const page_descriptors = @import("mem/page_descriptors.zig");

const Thread = scheduler.Thread;

comptime {
    _ = arch;
}

const test_archive = @embedFile("root.cpio");

export var device_tree_pointer: *void = undefined;

const temp_heap_size = 65535;
var temp_heap: [temp_heap_size]u8 = undefined;
var fba = std.heap.FixedBufferAllocator.init(&temp_heap);
const static_mem_allocator = fba.allocator();

pub const std_options: std.Options = .{
    .log_level = .debug,
    .logFn = kio.kernelLog,
    .page_size_min = 4096,
};

pub const std_options_debug_io: std.Io = std.Io.failing;

export const init_kernel_stack_size: usize = 65536;
export var init_kernel_stack: [init_kernel_stack_size]u8 align(16) = undefined;

pub fn panic(
    msg: []const u8,
    error_return_trace: ?*std.builtin.StackTrace,
    ret_addr: ?usize,
) noreturn {
    _ = arch.disableInterrupts();
    // force unlock in case the panic happened while it was locked
    kio.spinlock.unlock();

    _ = ret_addr;
    _ = error_return_trace;

    if (msg.len > 0) {
        std.log.err("KERNEL PANIC: {s}", .{msg});
    } else {
        std.log.err("KERNEL PANIC", .{});
    }

    std.log.err("Stack trace:", .{});

    var frame_pointer: usize = @frameAddress();
    while (frame_pointer != 0) {
        if (!mm.VirtualAddress.fromInt(frame_pointer).isHigherHalf()) continue;
        const next_base = frame_pointer - 2 * @sizeOf(usize);
        if (!std.mem.Alignment.of(usize).check(next_base)) {
            std.log.err("next frame base not aligned: 0x{x}", .{next_base});
            break;
        }
        const base: [*]usize = @ptrFromInt(next_base);

        frame_pointer = base[0];
        const ret_address = base[1];
        std.log.debug("  0x{x}", .{ret_address - @sizeOf(usize)});
    }

    while (true) {}
}

pub fn init(root_page_table: arch.PageTable, dt_ptr_virt: *void) noreturn {
    std.log.info("Device tree address: 0x{x}", .{@intFromPtr(dt_ptr_virt)});
    const dt = devicetree.readDeviceTreeBlob(static_mem_allocator, dt_ptr_virt) catch
        @panic("Failed to read device tree blob");

    const machine = dt.root().getProperty(.model) orelse @panic("Invalid device tree");
    std.log.info("Machine model: {s}", .{machine});

    // devicetree.printDeviceTree(&dt, 0, 0);

    mm.init(static_mem_allocator, &dt, root_page_table);

    var allocator: kernel_gpa.KernelGPA = undefined;
    allocator.init();
    const gpa = allocator.allocator();

    vfs.init();

    vfs.registerFileSystem(&ramfs.ram_file_system);
    vfs.registerFileSystem(&DeviceFilesystem.skeleton);
    vfs.registerFileSystem(&ProcessFilesystem.skeleton);

    const devfs = vfs.createFileSystem(gpa, "devfs") catch unreachable;
    const devfs_internal: *DeviceFilesystem = @ptrCast(@alignCast(devfs.internal_data));

    const procfs = vfs.createFileSystem(gpa, "procfs") catch unreachable;
    const procfs_internal: *ProcessFilesystem = @ptrCast(@alignCast(procfs.internal_data));

    // find interrupt controllers first
    devicetree.addDevices(&dt) catch @panic("TODO");

    // initialize the thread cache so that drivers can create
    // soft interrupts,
    // or TODO: make the drivers store the
    // Thread structure themselves
    const idle_thread = scheduler.init();
    _ = idle_thread;

    device.matchDeviceTreeDevices(&dt, devfs_internal);

    while (device.matchNonDeviceTreeDevices(devfs_internal)) {}

    device.enableInterrupts(gpa);

    Module.registerFsModules();

    pc_font.init();

    time.init(&dt) catch @panic("Failed to initialize timer");

    var mount_table: vfs.MountTable = .{
        .mount_count = 0,
        .mounts = null,
        .spinlock = .unlocked,
    };

    const ramfs_instance = vfs.createFileSystem(gpa, "ramfs") catch @panic("Failed to create ramfs");

    vfs.mountFileSystem(&mount_table, "/", ramfs_instance) catch @panic("Failed to mount /");
    // TODO: proper inode
    vfs.createDirectory(gpa, &mount_table, .fromInt(1), "/dev") catch @panic("Failed to create /dev directory");
    vfs.mountFileSystem(&mount_table, "/dev", devfs) catch @panic("Failed to mount /dev");
    vfs.createDirectory(gpa, &mount_table, .fromInt(2), "/proc") catch @panic("Failed to create /dev directory");
    vfs.mountFileSystem(&mount_table, "/proc", procfs) catch |err|
        std.debug.panic("Failed to mount /proc: {s}", .{@errorName(err)});

    console.init(gpa, devfs_internal, &framebuffer.framebuffers[0]) catch @panic("TODO");

    cpio.readInitramfsArchive(gpa, &mount_table, test_archive) catch |err| {
        std.log.err("Failed to read CPIO archive: {s}", .{@errorName(err)});
        @panic("");
    };

    mount_table.dump();
    vfs.dumpTree(&mount_table);

    const init_file_path = "/bin/shell";
    const init_file = vfs.openFile(&mount_table, null, init_file_path) catch
        @panic("Unable to open " ++ init_file_path);

    processes.init();

    _ = processes.spawnProcess(
        init_file,
        null,
        &mount_table,
        root_page_table,
        procfs_internal,
    ) catch |err| std.debug.panicExtra(null, "Failed to spawn init process: {s}", .{@errorName(err)});

    // interrupts must be enabled only after we spawned PID 1
    arch.enableInterrupts();

    while (true) {
        asm volatile ("wfi");
    }
}
