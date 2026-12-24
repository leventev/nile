.section .text

.option norvc

.altmacro

.set REGISTER_BYTES, 8

.set SAVED_GPR_COUNT, 31
.set THREAD_STATE_SSCRATCH_OFF, SAVED_GPR_COUNT * REGISTER_BYTES
.set THREAD_STATE_PC_OFF, (SAVED_GPR_COUNT + 1) * REGISTER_BYTES
.set THREAD_STATE_SSTATUS_OFF, (SAVED_GPR_COUNT + 2) * REGISTER_BYTES
.set THREAD_STATE_TRAP_VALUE_OFF, (SAVED_GPR_COUNT + 3) * REGISTER_BYTES
.set THREAD_STATE_TRAP_CAUSE_OFF, (SAVED_GPR_COUNT + 4) * REGISTER_BYTES
.set THREAD_STATE_SIZE, (SAVED_GPR_COUNT + 5) * REGISTER_BYTES

.set THREAD_KERNEL_SP_OFF, 0 * REGISTER_BYTES
.set THREAD_USER_SP_OFF, 1 * REGISTER_BYTES
.set THREAD_SWITCH_THREAD_PC_OFF, 2 * REGISTER_BYTES
.set THREAD_SWITCH_THREAD_SP_OFF, 3 * REGISTER_BYTES
.set THREAD_SWITCH_THREAD_STATUS_OFF, 4 * REGISTER_BYTES
.set THREAD_SWITCH_THREAD_SAVED_BASE_OFF, 5 * REGISTER_BYTES
.set THREAD_SWITCH_THREAD_SAVED_COUNT, 12

# 1 << 8
.set SSTATUS_SPP_MASK, 0b100000000

.macro writeGPR base, idx
        sd x\idx, ((\idx - 1) * REGISTER_BYTES)(\base)
.endm

.macro readGPR base, idx
        ld x\idx, ((\idx - 1) * REGISTER_BYTES)(\base)
.endm

.type trapHandlerSupervisorPreScheduler, @function
.global trapHandlerSupervisorPreScheduler
.align 4
trapHandlerSupervisorPreScheduler:
    # TODO: check for double fault?
    # TODO: pray there's enough stack left

    # allocate space for struct ThreadState
    addi sp, sp, -THREAD_STATE_SIZE

    writeGPR sp, 1
    # skip saving SP since we will save it later

    # save registers from x3 to x32
    .set i, 3
    .rept (32-3)
        writeGPR sp, %i
        .set i, i+1
    .endr

    # save the original SP
    addi t0, sp, THREAD_STATE_SIZE
    sd t0, (2 * REGISTER_BYTES)(sp)

    csrr t0, sscratch
    sd t0, (THREAD_STATE_SSTATUS_OFF)(sp)

    csrr t0, sepc
    sd t0, (THREAD_STATE_PC_OFF)(sp)
    csrr t0, sstatus 
    sd t0, (THREAD_STATE_SSTATUS_OFF)(sp)
    csrr t0, stval 
    sd t0, (THREAD_STATE_TRAP_VALUE_OFF)(sp)
    csrr t0, scause
    sd t0, (THREAD_STATE_TRAP_CAUSE_OFF)(sp)

    # since a0 is already saved we can move *ThreadState into it
    mv a0, sp

    call handlePreSchedulerTrap

    # will not return
.loop:
    j .loop

.type trapHandlerSupervisor, @function
.global trapHandlerSupervisor
.align 4
trapHandlerSupervisor:
    # on entry:
    # if SPP == supervisor
    #   tp = kernel's tp
    #   sscratch = 0
    # else (SPP == user)
    #   tp = user's tp
    #   sscratch = kernel's tp
    
    # move stack pointer from sscratch into tp and tp into sscratch
    csrrw tp, sscratch, tp

    bnez tp, .set_stack_user

    # if tp == 0 then we must set it to the kernel's tp which was swapped to sscratch
    csrr tp, sscratch
    # continue using SP as is
    sd sp, THREAD_USER_SP_OFF(tp)
    j .save_registers

.set_stack_user:
    # save user sp in the struct Thread
    sd sp, THREAD_USER_SP_OFF(tp)
    # load kernel sp from the struct Thread
    ld sp, THREAD_KERNEL_SP_OFF(tp)

.save_registers:
    # allocate space for struct ThreadState
    addi sp, sp, -THREAD_STATE_SIZE

    # since x2 is sp and x4 is tp we unroll the first few stores before the main loop
    writeGPR sp, 1
    writeGPR sp, 3

    # save registers from x5 to x32
    .set i, 5
    .rept (32-5)
        writeGPR sp, %i
        .set i, i+1
    .endr

    # save user SP from thread struct to thread state struct
    ld t0, THREAD_USER_SP_OFF(tp)
    sd t0, (1 * REGISTER_BYTES)(sp)

    # 
    csrr t0, sscratch
    sd t0, (THREAD_STATE_SSTATUS_OFF)(sp)

    csrr t0, sepc
    sd t0, (THREAD_STATE_PC_OFF)(sp)
    csrr t0, sstatus 
    sd t0, (THREAD_STATE_SSTATUS_OFF)(sp)
    csrr t0, stval 
    sd t0, (THREAD_STATE_TRAP_VALUE_OFF)(sp)
    csrr t0, scause
    sd t0, (THREAD_STATE_TRAP_CAUSE_OFF)(sp)

    # since a0 is already saved we can move *ThreadState into it
    mv a0, sp

    # write 0 to sscratch so if another trap occurs it uses the kernel tp
    csrw sscratch, x0

    call handleTrap

trap_return:
    ld t0, (THREAD_STATE_SSTATUS_OFF)(sp)
    and t0, t0, SSTATUS_SPP_MASK
    bnez t0, .load_registers
.set_sscratch:
    # if we are returning to userspace (user mode) then sscratch must contain kernel's tp
    # otherwise 0 which is the current value

    csrrw tp, sscratch, tp
.load_registers:
    ld t0, (THREAD_STATE_PC_OFF)(sp)
    csrw sepc, t0
    ld t0, (THREAD_STATE_SSTATUS_OFF)(sp)
    csrw sstatus, t0

    # since x2 is sp we unroll the first few stores before the main loop
    readGPR sp, 1
    readGPR sp, 3

    # load registers from x4 to x32
    .set i, 5
    .rept (32-5)
        readGPR sp, %i
        .set i, i+1
    .endr

    readGPR sp, 2
    sret

.macro writeSavedGPR idx
        sd s\idx, (THREAD_SWITCH_THREAD_SAVED_BASE_OFF + \idx * REGISTER_BYTES)(tp)
.endm

.macro readSavedGPR idx
        ld s\idx, (THREAD_SWITCH_THREAD_SAVED_BASE_OFF + \idx * REGISTER_BYTES)(tp)
.endm

.type switchThread, @function
.global switchThread
.align 4
switchThread:
    # a0 (and tp) contains the current thread's thread info pointer
    # a1 contains the next thread's thread info pointer

    sd ra, THREAD_SWITCH_THREAD_PC_OFF(tp)
    sd sp, THREAD_SWITCH_THREAD_SP_OFF(tp)
    csrr t0, sstatus
    sd t0, THREAD_SWITCH_THREAD_STATUS_OFF(tp)

    .set i, 0
    .rept THREAD_SWITCH_THREAD_SAVED_COUNT
        writeSavedGPR %i
        .set i, i+1
    .endr
    
    mv tp, a1

    ld ra, THREAD_SWITCH_THREAD_PC_OFF(tp)
    ld sp, THREAD_SWITCH_THREAD_SP_OFF(tp)
    ld t0, THREAD_SWITCH_THREAD_STATUS_OFF(tp)
    csrw sstatus, t0

    .set i, 0
    .rept THREAD_SWITCH_THREAD_SAVED_COUNT
        readSavedGPR %i
        .set i, i+1
    .endr

    ret

.type enterUserThread, @function
.global enterUserThread
enterUserThread:
    # tp is already set
    j trap_return

.type enterKernelThread, @function
.global enterKernelThread
enterKernelThread:
    # TODO
    j enterKernelThread

.type enterSoftIrq, @function
.global enterSoftIrq
.align 4
enterSoftIrq:
    # s0 contains the function to jump to
    # s1 contains the argument to the function
    mv a0, s1
    jalr ra, s0, 0
    
    call finishSoftIrq
