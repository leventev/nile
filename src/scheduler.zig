const std = @import("std");
const config = @import("config.zig");
const slab_allocator = @import("mem/slab_allocator.zig");
const buddy_allocator = @import("mem/buddy_allocator.zig");
const arch = @import("arch/arch.zig");
const mm = @import("mem/mm.zig");
const Process = @import("Process.zig");
const device = @import("device.zig");
const sync = @import("sync.zig");

const Device = device.Device;
const ThreadState = arch.ThreadState;

const log = std.log.scoped(.scheduler);

const stack_size_order = 4;
const stack_size = @shlExact(1, stack_size_order) * 4096;

pub var scheduler_lock: sync.Spinlock = .unlocked;
pub var running_threads: ?*Thread = null;
pub var threads_available: std.bit_set.ArrayBitSet(usize, Thread.Id.max) = .full;

var thread_cache: slab_allocator.ObjectCache(Thread) = .{};

pub const Error = error{
    no_available_threads,
    out_of_memory,
};

// TODO: possibly make Thread an extern struct too so a pointer to thread_info could be coerced
// into a Thread pointer
pub const Thread = struct {
    thread_info: ThreadInfo,
    /// Start of the kernel stack.
    kernel_stack_top: mm.VirtualAddress,

    kernel_stack_size: usize,

    /// ID of the thread. Every thread regardless of purpose has a unique ID.
    id: Id,

    ///
    scheduler_list_next: ?*Thread,

    /// The type/purpose of the thread.
    purpose: Purpose,

    pub const ThreadInfo = extern struct {
        /// Used by trap entry code.
        kernel_stack_pointer: mm.VirtualAddress,

        /// Used by trap entry code.
        user_stack_pointer: mm.VirtualAddress,

        /// Buffer for registers saved in switchThread.
        switch_thread_buffer: extern struct {
            /// Return address (where switchThread was called from).
            pc: mm.VirtualAddress,

            /// Stack pointer.
            sp: mm.VirtualAddress,

            status: usize,

            /// Callee saved registers.
            saved_registers: [ThreadState.switch_thread_saved_count]usize,
        },
    };

    pub const Id = enum(usize) {
        _,
        pub const max = 8192;
    };

    pub const Purpose = union(enum) {
        general_user: GeneralUser,
        general_kernel: GeneralKernel,

        /// A soft interrupt handler is scheduled by the actual interrupt handler.
        soft_interrupt: SoftInterruptHandler,
    };

    pub const GeneralUser = struct {
        process_list_next: ?*Thread,

        /// Which process the thread belongs to.
        owner_process: *Process,
    };

    pub const GeneralKernel = struct {};

    pub const SoftInterruptHandler = struct {
        dev: *device.Device,
        callback: *const fn (dev: *device.Device) void,

        queued: bool,
        running: bool,
    };

    /// Allocate space on the kernel stack for a ThreadState struct. This is only called when
    /// a Thread is initialized.
    pub fn allocateInitialThreadState(self: *Thread) *ThreadState {
        const kernel_stack_bottom = self.kernel_stack_top.add(self.kernel_stack_size);
        self.thread_info.kernel_stack_pointer = kernel_stack_bottom.sub(@sizeOf(ThreadState));
        return self.thread_info.kernel_stack_pointer.asPtr(*ThreadState);
    }
};

pub fn queueSoftInterruptHandler(thread: *Thread) void {
    const interrupts_enabled = scheduler_lock.lockInterrupt();
    defer scheduler_lock.unlockInterrupt(interrupts_enabled);

    std.debug.assert(thread.purpose == .soft_interrupt);

    if (thread.purpose.soft_interrupt.queued) return;
    thread.purpose.soft_interrupt.queued = true;

    if (thread.purpose.soft_interrupt.running) return;
    appendRunningThreadLocked(thread);
}

/// Append a thread at the end of the running threads linked list.
fn appendRunningThreadLocked(thread: *Thread) void {
    var next_ptr = &running_threads;
    while (next_ptr.*) |added_thread| : (next_ptr = &added_thread.scheduler_list_next) {
        // check whether a thread is already added
        if (config.debug_scheduler) {
            if (@intFromPtr(added_thread) == @intFromPtr(thread)) {
                std.debug.panicExtra(
                    null,
                    "trying to append an already queued thread to running threads list, TID: {}",
                    .{@backingInt(added_thread.id)},
                );
            }
        }
    }

    next_ptr.* = thread;
    thread.scheduler_list_next = null;
}

/// Get the lowest available thread ID
fn nextThreadIdLocked() Error!Thread.Id {
    const thread_id_int = threads_available.toggleFirstSet() orelse
        return error.no_available_threads;
    return @fromBackingInt(@intCast(thread_id_int));
}

pub fn newSoftInterruptHandler(
    callback: *const fn (dev: *Device) void,
    dev: *Device,
) Error!*Thread {
    const thread_id = blk: {
        const interrupts_enabled = scheduler_lock.lockInterrupt();
        defer scheduler_lock.unlockInterrupt(interrupts_enabled);
        break :blk try nextThreadIdLocked();
    };

    var thread: *Thread = thread_cache.alloc() catch return error.out_of_memory;
    thread.id = thread_id;

    thread.purpose = .{
        .soft_interrupt = .{
            .callback = callback,
            .dev = dev,
            .queued = false,
            .running = false,
        },
    };

    // TODO: smaller stack size or on demand by the caller
    const stack_top = buddy_allocator.allocBlock(stack_size_order) catch return error.out_of_memory;
    thread.kernel_stack_top = mm.physicalToVirtual(stack_top.physical());
    thread.kernel_stack_size = std.math.shl(usize, 1, 12 + stack_size_order);
    thread.thread_info.kernel_stack_pointer = thread.kernel_stack_top;

    const callback_addr = @intFromPtr(callback);

    if (config.debug_scheduler) {
        std.log.debug("new soft interrupt thread(TID={}), callback: 0x{x}, kernel stack top: 0x{x}, dev: {s}", .{
            thread_id,
            callback_addr,
            stack_top.physical().int,
            dev.name,
        });
    }

    return thread;
}

/// Create a new kernel thread
pub fn newKernelThread(entry_point_fn: *const fn () void) Error!*Thread {
    const thread_id = blk: {
        const interrupts_enabled = scheduler_lock.lockInterrupt();
        defer scheduler_lock.unlockInterrupt(interrupts_enabled);
        break :blk try nextThreadIdLocked();
    };

    var thread: *Thread = thread_cache.alloc() catch return error.out_of_memory;
    thread.id = thread_id;

    thread.purpose = .{
        .general_kernel = .{},
    };

    const kernel_stack_top = buddy_allocator.allocBlock(stack_size_order) catch
        return error.out_of_memory;
    thread.kernel_stack_top = mm.physicalToVirtual(kernel_stack_top.physical());
    thread.kernel_stack_size = std.math.shl(usize, 1, 12 + stack_size_order);
    thread.thread_info.kernel_stack_pointer = thread.kernel_stack_top;

    const entry_point: mm.VirtualAddress = .fromInt(@intFromPtr(entry_point_fn));
    arch.setupNewGeneralKernelThread(thread, entry_point);
    {
        const interrupts_enabled = scheduler_lock.lockInterrupt();
        defer scheduler_lock.unlockInterrupt(interrupts_enabled);
        appendRunningThreadLocked(thread);
    }

    if (config.debug_scheduler) {
        std.log.debug("new kernel thread(TID={}), entry point: 0x{x}, kernel stack top: 0x{x}", .{
            thread_id,
            entry_point.int,
            kernel_stack_top.physical().int,
        });
    }

    return thread;
}

/// Create a new user thread
pub fn newUserThread(
    entry_point_addr: usize,
    user_stack_bottom_addr: usize,
    owner_process: *Process,
    arguments_array_size: ?usize,
) Error!*Thread {
    const thread_id = blk: {
        const interrupts_enabled = scheduler_lock.lockInterrupt();
        defer scheduler_lock.unlockInterrupt(interrupts_enabled);
        break :blk try nextThreadIdLocked();
    };

    var thread: *Thread = thread_cache.alloc() catch return error.out_of_memory;
    thread.id = thread_id;

    const stack_top = buddy_allocator.allocBlock(stack_size_order) catch return error.out_of_memory;
    thread.kernel_stack_top = mm.physicalToVirtual(stack_top.physical());
    thread.kernel_stack_size = std.math.shl(usize, 1, 12 + stack_size_order);
    thread.thread_info.kernel_stack_pointer = thread.kernel_stack_top;

    thread.purpose = .{
        .general_user = .{
            .owner_process = owner_process,
            .process_list_next = null,
        },
    };

    // TODO: process lock
    var next_ptr = &owner_process.associated_threads;
    while (next_ptr.*) |added_thread| {
        next_ptr = &added_thread.purpose.general_user.process_list_next;
    }
    next_ptr.* = thread;

    arch.setupNewGeneralUserThread(
        thread,
        .fromInt(entry_point_addr),
        .fromInt(user_stack_bottom_addr),
        arguments_array_size,
    );
    {
        const interrupts_enabled = scheduler_lock.lockInterrupt();
        defer scheduler_lock.unlockInterrupt(interrupts_enabled);
        appendRunningThreadLocked(thread);
    }

    if (config.debug_scheduler) {
        std.log.debug("new user thread(TID={}), entry point: 0x{x}, kernel stack top: 0x{x}", .{
            thread_id,
            entry_point_addr,
            thread.kernel_stack_top.int,
        });
    }

    return thread;
}

/// Removes a running thread from the running queue.
/// The thread is freed thus the pointer becomes invalid.
/// The function does not schedule the new first thread.
fn removeThreadLocked(thread: *Thread) void {
    // TODO: remove from waitlist if in one
    var next_ptr = &running_threads;

    threads_available.set(@backingInt(thread.id));

    // TODO: maybe use a doubly linked list to avoid iterating
    while (next_ptr.*) |added_thread| : (next_ptr = &added_thread.scheduler_list_next) {
        if (added_thread != thread) continue;

        next_ptr.* = thread.scheduler_list_next;
        thread_cache.free(thread);
        return;
    }

    @panic("Trying to remove thread that is not in the running threads list");
}

pub fn dumpRunningThreads() void {
    const interrupts_enabled = scheduler_lock.lockInterrupt();
    defer scheduler_lock.unlockInterrupt(interrupts_enabled);

    std.log.debug("running threads:", .{});
    var next_ptr = &running_threads;
    while (next_ptr.*) |thread| : (next_ptr = &thread.scheduler_list_next) {
        std.log.debug("{}", .{thread.id});
    }
}

pub export fn finishSoftIrq() void {
    std.log.debug("finish soft irq", .{});
    const interrupts_enabled = scheduler_lock.lockInterrupt();
    const current_thread = getCurrentThread();
    switch (current_thread.purpose) {
        .soft_interrupt => |*soft_int| {
            soft_int.running = false;
        },
        else => unreachable,
    }
    scheduler_lock.unlockInterrupt(interrupts_enabled);

    scheduleNextThread();
}

/// Force schedule
pub fn scheduleNextThread() void {
    std.log.debug("sched", .{});
    // TODO: locking here needs to be better
    const interrupts_enabled = scheduler_lock.lockInterrupt();

    const prev_thread = popCurrentThreadLocked();
    switch (prev_thread.purpose) {
        .soft_interrupt => |*soft_int| {
            if (soft_int.running or soft_int.queued) {
                soft_int.queued = false;
                appendRunningThreadLocked(prev_thread);
            }
        },
        .general_user, .general_kernel => {
            appendRunningThreadLocked(prev_thread);
        },
    }

    const next_thread = getCurrentThread();
    scheduler_lock.unlockInterrupt(interrupts_enabled);

    if (config.debug_scheduler) {
        log.debug("schedule next thread: TID {}", .{@backingInt(next_thread.id)});
    }

    switch (next_thread.purpose) {
        .general_user => |user| {
            // TODO: check if its already the same one
            arch.switchAddressSpace(user.owner_process.root_page_table);
        },
        .soft_interrupt => |*soft_int| {
            if (!soft_int.running) {
                next_thread.thread_info.switch_thread_buffer = .{
                    .pc = .fromInt(@intFromPtr(&arch.enterSoftIrq)),
                    .sp = next_thread.kernel_stack_top.add(next_thread.kernel_stack_size),
                    .status = @as(usize, @bitCast(arch.soft_irq_thread_default_status)),
                    .saved_registers = [2]usize{
                        @intFromPtr(soft_int.callback),
                        @intFromPtr(soft_int.dev),
                    } ++ @as([ThreadState.switch_thread_saved_count - 2]usize, @splat(0)),
                };
                soft_int.running = true;
                soft_int.queued = false;
            }
        },
        else => {},
    }

    _ = arch.switchThread(&prev_thread.thread_info, &next_thread.thread_info);
}

/// Sets
pub fn forceScheduleNextThread() void {
    // interrupts *SHOULD* already be disabled by the arch specific function that calls this
    std.log.debug("force schedule", .{});

    scheduleNextThread();
}

pub fn destroyProcessThreads(process: *Process) void {
    const interrupts_enabled = scheduler_lock.lockInterrupt();
    defer scheduler_lock.unlockInterrupt(interrupts_enabled);

    var next_ptr = &process.associated_threads;
    while (next_ptr.*) |thread| : (next_ptr = &thread.purpose.general_user.process_list_next) {
        removeThreadLocked(thread);
    }
}

pub fn getCurrentThread() *Thread {
    return running_threads orelse @panic("Running threads list is empty, sentinel is not running?");
}

fn popCurrentThreadLocked() *Thread {
    const thread = running_threads orelse @panic("Running threads list is empty, sentinel is not running?");
    running_threads = thread.scheduler_list_next;
    return thread;
}

pub fn tick() void {
    scheduleNextThread();
}

/// Initialize the scheduler.
pub fn init() *Thread {
    thread_cache = slab_allocator.createObjectCache(Thread);
    const idle_thread = newKernelThread(sentinel_thread) catch unreachable;
    arch.setupScheduler(idle_thread);
    return idle_thread;
}

// TODO: abstract
fn sentinel_thread() void {
    while (true) {
        asm volatile ("wfi");
    }
}
