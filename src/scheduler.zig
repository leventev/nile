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

// TODO: maybe abstract this so other code can use a Queue too
// TODO: maybe make it a doubly linked list
pub const ThreadQueue = struct {
    head: ?*Thread = null,
    count: usize = 0,

    /// Append a thread at the end of the queue.
    /// It is assumed that the caller has locked the scheduler lock before calling this function.
    pub fn append(self: *ThreadQueue, thread: *Thread) void {
        var next_ptr = &self.head;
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

        self.count += 1;
        next_ptr.* = thread;
        thread.scheduler_list_next = null;
    }

    pub fn remove(self: *ThreadQueue, thread: *Thread) void {
        var next_ptr = &self.head;
        while (next_ptr.*) |added_thread| : (next_ptr = &added_thread.scheduler_list_next) {
            if (added_thread != thread) continue;

            next_ptr.* = thread.scheduler_list_next;
            self.count -= 1;
            return;
        }

        @panic("Trying to remove thread which is not in the queue");
    }

    pub fn pop(self: *ThreadQueue) ?*Thread {
        if (self.head) |head| {
            self.head = head.scheduler_list_next;
            self.count -= 1;
            return head;
        }

        return null;
    }
};

/// Moves the thread from the running list to the waiting list. The caller must lock the scheduler
/// lock before calling this function.
inline fn runningToWaiting(thread: *Thread) void {
    std.debug.assert(thread.running);
    running_threads.remove(thread);
    waiting_threads.append(thread);
    thread.running = false;
}

/// Moves the thread from the waiting list to the running list. The caller must lock the scheduler
/// lock before calling this function.
inline fn waitingToRunning(thread: *Thread) void {
    std.debug.assert(!thread.running);
    waiting_threads.remove(thread);
    running_threads.append(thread);
    thread.running = true;
}

pub var running_threads: ThreadQueue = .{};
pub var waiting_threads: ThreadQueue = .{};
pub var threads_available: std.bit_set.ArrayBitSet(usize, Thread.Id.max) = .full;

var thread_cache: slab_allocator.ObjectCache(Thread) = .{};

var idle_thread: *Thread = undefined;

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

    /// Pointer to the next thread either in the running list or the wait list.
    /// When moving from one list to another (running -> wait or wait -> running) the thread
    /// must first be removed from the original list before appending to the new list, since this
    /// field is shared between them.
    scheduler_list_next: ?*Thread,

    /// The type/purpose of the thread.
    purpose: Purpose,

    running: bool,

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

    waitingToRunning(thread);
}

/// Remove a thread from the wait list and put it in the running list.
pub fn wakeThread(thread: *Thread) void {
    const ints_enabled = scheduler_lock.lockInterrupt();
    defer scheduler_lock.unlockInterrupt(ints_enabled);

    std.debug.assert(!thread.running);

    waitingToRunning(thread);
}

/// Remove a thread from the running list and put it in the waiting list.
pub fn waitThread(thread: *Thread) void {
    const ints_enabled = scheduler_lock.lockInterrupt();
    defer scheduler_lock.unlockInterrupt(ints_enabled);

    runningToWaiting(thread);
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
    thread.running = false;

    {
        const interrupts_enabled = scheduler_lock.lockInterrupt();
        defer scheduler_lock.unlockInterrupt(interrupts_enabled);
        waiting_threads.append(thread);
    }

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
    std.log.debug("new kernel thread", .{});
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
    thread.running = true;

    const entry_point: mm.VirtualAddress = .fromInt(@intFromPtr(entry_point_fn));
    arch.setupNewGeneralKernelThread(thread, entry_point);
    {
        const interrupts_enabled = scheduler_lock.lockInterrupt();
        defer scheduler_lock.unlockInterrupt(interrupts_enabled);
        running_threads.append(thread);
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
    thread.running = true;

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
        running_threads.append(thread);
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
    // TODO: remove from semaphore waitlist if in one

    if (thread.running) {
        running_threads.remove(thread);
    } else {
        waiting_threads.remove(thread);
    }

    threads_available.set(@backingInt(thread.id));

    thread_cache.free(thread);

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

    scheduleNextThread(false);
}

/// Force schedule
pub fn scheduleNextThread(current_will_wait: bool) void {
    // TODO: locking here needs to be better
    const interrupts_enabled = scheduler_lock.lockInterrupt();

    const prev_thread = running_threads.pop() orelse unreachable;

    if (current_will_wait) {
        waiting_threads.append(prev_thread);
        prev_thread.running = false;
    } else {
        switch (prev_thread.purpose) {
            .soft_interrupt => |*soft_int| {
                // TODO: probably distinguish between running or queued
                if (soft_int.running or soft_int.queued) {
                    soft_int.queued = false;
                    running_threads.append(prev_thread);
                } else {
                    waiting_threads.append(prev_thread);
                    prev_thread.running = false;
                    soft_int.running = false;
                }
            },
            .general_user, .general_kernel => {
                // move idle thread to wait list if there are actual threads running
                if (prev_thread == idle_thread and running_threads.count > 1) {
                    waiting_threads.append(prev_thread);
                    prev_thread.running = false;
                } else {
                    running_threads.append(prev_thread);
                    prev_thread.running = true;
                }
            },
        }
    }

    std.log.debug("total used threads: {} running thread count: {} waiting thread count: {}", .{
        threads_available.capacity() - threads_available.count(),
        running_threads.count,
        waiting_threads.count,
    });
    std.debug.assert(running_threads.count + waiting_threads.count == threads_available.capacity() - threads_available.count());
    if (running_threads.count == 0) {
        waitingToRunning(idle_thread);
    }

    var next_thread = getCurrentThread();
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

pub fn destroyProcessThreads(process: *Process) void {
    const interrupts_enabled = scheduler_lock.lockInterrupt();
    defer scheduler_lock.unlockInterrupt(interrupts_enabled);

    var next_ptr = &process.associated_threads;
    while (next_ptr.*) |thread| : (next_ptr = &thread.purpose.general_user.process_list_next) {
        removeThreadLocked(thread);
    }
}

pub fn getCurrentThread() *Thread {
    return running_threads.head orelse @panic("Running threads list is empty, sentinel is not running?");
}

pub fn tick() void {
    scheduleNextThread(false);
}

/// Initialize the scheduler.
pub fn init() *Thread {
    thread_cache = slab_allocator.createObjectCache(Thread);
    idle_thread = newKernelThread(sentinel_thread) catch unreachable;
    arch.setupScheduler(idle_thread);
    return idle_thread;
}

// TODO: abstract
fn sentinel_thread() void {
    while (true) {
        asm volatile ("wfi");
    }
}
