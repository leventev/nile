const root = @import("root");
const std = @import("std");
const sbi = @import("sbi.zig");
const riscv64_mm = @import("mm.zig");
const mm = @import("../../mem/mm.zig");
const kio = @import("../../kio.zig");
const trap = @import("trap.zig");
const timer = @import("timer.zig");
const registers = @import("registers.zig");
pub const ThreadState = registers.ThreadState;
const scheduler = @import("../../scheduler.zig");
const CSR = @import("csr.zig").CSR;
const config = @import("../../config.zig");
const arch = @import("../arch.zig");

const Thread = scheduler.Thread;

pub const enableInterrupts = trap.enableInterrupts;
pub const disableInterrupts = trap.disableInterrupts;

pub const switchAddressSpace = riscv64_mm.switchAddressSpace;
pub const unmapAddressSpace = riscv64_mm.unmapAddressSpace;
pub const copyPageTable = riscv64_mm.copyPageTable;
pub const mapRegion = riscv64_mm.mapRegion;
pub const PageTable = riscv64_mm.PageTable;
pub const setupPageDescriptors = riscv64_mm.setupPageDescriptors;

pub const page_size = riscv64_mm.page_size;
pub const entries_per_table = riscv64_mm.entries_per_table;

extern const __global_pointer: ?void;

const log = std.log.scoped(.riscv64);

const kernel_physical_address = 0x80200000;
const kernel_virtual_address = 0xffffffffc0000000;
const kernel_entry_virtual_address = 0xffffffffc0200000;
pub const kernel_virtual_offset = kernel_entry_virtual_address - kernel_physical_address;

pub const kernel_addresses = arch.KernelMemoryAddresses{
    .higher_half = riscv64_mm.higher_half_address.int,
    .frame_descriptors = riscv64_mm.frame_descriptors_address,
    .kernel = kernel_virtual_address,
    .kernel_entry = kernel_entry_virtual_address,
    .kernel_virtual_offset = kernel_virtual_offset,
};

pub const thread_default_status = registers.SStatus{
    .supervisor_user_memory_accessable = true,
    .executable_memory_read = false,
    .supervisor_previous_privilege = .supervisor,
    .supervisor_interrupt_enable = true,
    .supervisor_previous_interrupt_enable = false,
    .float_status = .off,
    .vector_status = .off,
    .user_big_endian = false,
    .user_xlen = .x64,
    .state_dirty = false,
    .extra_extension_status = .all_off,
    .__reserved1 = 0,
    .__reserved2 = 0,
    .__reserved3 = 0,
    .__reserved4 = 0,
    .__reserved5 = 0,
    .__reserved6 = 0,
    .__reserved7 = 0,
};

pub fn printThreadState(
    comptime log_level: std.log.Level,
    state: *ThreadState,
    options: arch.PrintThreadStateOptions,
) void {
    const logFn = switch (log_level) {
        .debug => log.debug,
        .info => log.info,
        .err => log.err,
        .warn => log.warn,
    };

    if (options.general_purpose)
        state.printGPRs(log_level);

    if (options.status)
        state.status.print(log_level);

    if (options.program_counter)
        logFn("PC=0x{x}", .{state.pc});

    if (options.root_page_table) {
        const satp = riscv64_mm.readSATP();
        const satp_phys = satp.physical_page_number * arch.page_size;
        logFn("SATP=0x{x}", .{satp_phys});
    }
}

fn setupThreadState(
    thread_state: *ThreadState,
    entry_point: mm.VirtualAddress,
    stack_bottom: mm.VirtualAddress,
    is_user: bool,
    interrupt_enable: bool,
) void {
    thread_state.gprs =
        if (config.debug_scheduler)
            [_]u64{0xAA_BB_CC_DD_AA_BB_CC_DD} ** ThreadState.used_gpr_count
        else
            [_]u64{0x00} ** ThreadState.used_gpr_count;

    thread_state.pc = @intCast(entry_point.int);

    thread_state.status = .{
        .executable_memory_read = true,
        .extra_extension_status = .all_off,
        .float_status = .off,
        .state_dirty = false,
        .supervisor_interrupt_enable = interrupt_enable,
        .supervisor_previous_interrupt_enable = true,
        .supervisor_previous_privilege = if (is_user) .user else .supervisor,
        .supervisor_user_memory_accessable = true,
        .user_big_endian = false,
        .user_xlen = .x64,
        .vector_status = .off,
        .__reserved1 = 0,
        .__reserved2 = 0,
        .__reserved3 = 0,
        .__reserved4 = 0,
        .__reserved5 = 0,
        .__reserved6 = 0,
        .__reserved7 = 0,
    };

    thread_state.gprs[ThreadState.stack_ptr] = stack_bottom.int;
    thread_state.gprs[ThreadState.global_data_ptr] = @intFromPtr(&__global_pointer);

    std.log.warn("setupThreadState SUM={} raw=0x{x} is_user={}", .{
        thread_state.status.supervisor_user_memory_accessable,
        @as(u64, @bitCast(thread_state.status)),
        is_user,
    });
}

extern fn enterKernelThread() void;
extern fn enterUserThread() void;

pub fn setupNewGeneralKernelThread(thread: *Thread, entry_point_addr: mm.VirtualAddress) void {
    std.debug.assert(thread.purpose == .general_kernel);

    const kernel_stack_bottom = thread.kernel_stack_top.add(thread.kernel_stack_size);
    const thread_state = thread.allocateInitialThreadState();

    setupThreadState(thread_state, entry_point_addr, kernel_stack_bottom, false, true);

    thread.thread_info.switch_thread_buffer.pc = .fromInt(@intFromPtr(&enterKernelThread));
    thread.thread_info.switch_thread_buffer.sp = thread.thread_info.kernel_stack_pointer;
    thread.thread_info.switch_thread_buffer.saved_registers = undefined;
}

pub fn setupNewGeneralUserThread(
    thread: *Thread,
    entry_point_addr: mm.VirtualAddress,
    user_stack_bottom_addr: mm.VirtualAddress,
    stack_arguments_array_size: ?usize,
) void {
    std.debug.assert(thread.purpose == .general_user);

    const thread_state = thread.allocateInitialThreadState();

    setupThreadState(thread_state, entry_point_addr, user_stack_bottom_addr, true, true);

    if (stack_arguments_array_size) |arg_arr_size| {
        setupInitialStack(thread_state, user_stack_bottom_addr, arg_arr_size);
    }

    thread.thread_info.switch_thread_buffer.pc = .fromInt(@intFromPtr(&enterUserThread));
    thread.thread_info.switch_thread_buffer.sp = thread.thread_info.kernel_stack_pointer;
    thread.thread_info.switch_thread_buffer.saved_registers = undefined;

    thread_state.printRegs(.debug);
}

pub fn setupInitialStack(
    thread_state: *ThreadState,
    user_stack_bottom: mm.VirtualAddress,
    user_stack_argument_size: usize,
) void {
    thread_state.gprs[ThreadState.argument_0] = user_stack_bottom.int - user_stack_argument_size;
    thread_state.gprs[ThreadState.argument_1] = user_stack_argument_size;
    thread_state.gprs[ThreadState.stack_ptr] = std.mem.alignBackward(
        usize,
        thread_state.gprs[ThreadState.stack_ptr] - user_stack_argument_size,
        16,
    );
}

pub const clock_source = timer.riscv_clock_source;

fn sbiWriteBytes(bytes: []const u8) ?usize {
    const phys_ptr: usize = @intFromPtr(bytes.ptr) - kernel_virtual_offset;
    sbi.debugConsoleWrite(phys_ptr, bytes.len) catch return null;
    return bytes.len;
}

pub extern fn switchThread(
    current_thread_info: *Thread.ThreadInfo,
    next_thread_info: *Thread.ThreadInfo,
) *Thread.ThreadInfo;

pub extern fn enterSoftIrq() void;

pub export fn initRiscv64(
    hart_id: usize,
    dt_phys: usize,
    root_page_table_phys: usize,
) noreturn {
    _ = hart_id;

    kio.addBackend(.{
        .name = "riscv64-sbi",
        .priority = 100,
        .writeBytes = sbiWriteBytes,
    }) catch unreachable;

    std.log.info("Starting nile(riscv64)...", .{});
    const sbi_version = sbi.getSpecificationVersion();
    const sbi_version_major = sbi_version >> 24;
    const sbi_version_minor = sbi_version & 0x00FFFFFF;
    const sbi_impl_id = sbi.getImplementationID();
    const sbi_impl_str: []const u8 = if (sbi_impl_id < sbi.sbi_implementations.len)
        sbi.sbi_implementations[sbi_impl_id]
    else
        "Unknown";
    const sbi_implementation_version = sbi.getImplementationVersion();

    std.log.info("SBI specification version: {}.{}", .{ sbi_version_major, sbi_version_minor });
    std.log.info("SBI implementation: {s} (ID={x}) version: 0x{x}", .{ sbi_impl_str, sbi_impl_id, sbi_implementation_version });

    const dt_ptr_virt: *void = @ptrFromInt(dt_phys + kernel_virtual_offset);
    const root_page_table_virt: usize = root_page_table_phys + kernel_virtual_offset;

    const root_page_table = PageTable{ .entries = @ptrFromInt(root_page_table_virt) };

    riscv64_mm.setupPaging(root_page_table);
    trap.init();

    root.init(root_page_table, dt_ptr_virt);
}
