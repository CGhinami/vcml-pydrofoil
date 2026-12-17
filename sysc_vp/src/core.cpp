/******************************************************************************
 *                                                                            *
 * Copyright 2026 Chiara Ghinami                                              *
 *                                                                            *
 * This software is licensed under the MIT license found in the               *
 * LICENSE file at the root directory of this source tree.                    *
 *                                                                            *
 ******************************************************************************/

#include "core.h"
#include <cstdio>
#include "riscv_arch.h"

namespace core {

// There is the possibility of overwriting the 
// default path with an environmental variable
static std::string get_pylib_path()
{
    const char* lib = std::getenv("PYDROFOIL_LIB");
    return lib && *lib ? lib : DEFAULT_PYDROFOIL_LIB;
}

PydrofoilCore::PydrofoilCore(const sc_core::sc_module_name& name, uint64_t hart_id):
    vcml::processor(name, "riscv"),
    elf("elf", ""),
    arch_name("arch_name", "rv64"),
    verbosity("verbose", false),
    htif_tohost("htif_tohost", 0),
    pylib_path("pydrofoil_lib", get_pylib_path()),
    profile("profile", false),
    hart_id(hart_id),
    cpu(nullptr),
    n_cycles(0),
    use_dmi(true),
    dmi_preload({0,0}),
    has_dmi_preload(false),
    core_arch(arch_name.c_str(), arch_name == "rv64" ? 64 : 32, architecture::regdb_riscv, 33),
    current_simtask(nullptr),
    insns_per_tick(0),
    stop_worker(false)
{
    mwr::log_info("Running with arch: %d bit", 8 * core_arch.word_size());
    set_little_endian(); // Otherwise the gdbserver inverts the bytes it reads

    // async is a property of the processor, if true we should run in parallel
    std::string err = lib.load(pylib_path.get());
    VCML_ERROR_ON(!err.empty(), "hart %lu: %s", (unsigned long)hart_id, err.c_str());

    python_worker_thread = std::thread(&PydrofoilCore::python_worker_loop, this);

    backend::PythonTask task;
    task.py_funct = backend::Funct::Init;
    task.arg = arch_name;
    task_mailbox.submit(task); // blocks (spinning) until the worker thread has handled it

    set_verbosity(verbosity.get());

    for(size_t i = 0; i < core_arch.reg_number(); ++i)
        define_cpureg_rw(i, core_arch.get_regs_ptr()[i].gdb_name, core_arch.word_size());
}


PydrofoilCore::~PydrofoilCore()
{
    if(cpu) {
        backend::PythonTask task;
        task.py_funct = backend::Funct::FreeCpu;

        // stop_worker must be set before submitting so that
        // the python worker first services the request and then exits
        stop_worker = true;
        task_mailbox.submit(task);
    }

    python_worker_thread.join();
}


void PydrofoilCore::interrupt(size_t irq, bool set)
{
    if(irq >= NIRQ_LINES)
        return;

    // Watch out, 1 by definition is a signed int
    const uint64_t mask = uint64_t{1} << irq_to_mip_bit[irq];

    // fetch or/and ensure atomic operations!
    if(set)
        irq_lines.fetch_or(mask, std::memory_order_release);
    else
        irq_lines.fetch_and(~mask, std::memory_order_release);
}


bool PydrofoilCore::write_reg_dbg(size_t regno, const void* buf, size_t len)
{
    if(regno == 0)
        return true;

    if(len != core_arch.word_size())
        return false;

    backend::PythonTask task;
    task.py_funct = backend::Funct::WriteReg;
    size_t reg_val;

    std::string reg_name = core_arch.get_regs_ptr()[regno].x_name;
    std::memcpy(&reg_val, buf, len);
    task.arg = backend::WriteRegArgs{reg_name.c_str(), reg_val};

    task_mailbox.submit(task);
    return task.result;
}


bool PydrofoilCore::read_reg_dbg(size_t regno, void* buf, size_t len)
{
    if(regno == 0) {
        std::memcpy(buf, &regno, core_arch.word_size()); // We just copy 0
        return true;
    }

    if(len != core_arch.word_size())
        return false;

    std::string reg_name = core_arch.get_regs_ptr()[regno].x_name;

    backend::PythonTask task;
    task.py_funct = backend::Funct::ReadReg;
    task.arg = reg_name;
    task_mailbox.submit(task);

    uint64_t reg_val = task.result;
    std::memcpy(buf, &reg_val, len); // Truncates if sizeof reg_val > word_size (only works with little-endian!)

    return true;
}


void PydrofoilCore::check_for_dmi_regions()
{
    for(const tlm::tlm_dmi& dmi : data.dmi_cache().get_entries()) {
        if(mem_regions.find(dmi.get_start_address()) == mem_regions.end()) {
            uint64_t s = dmi.get_start_address();
            uint64_t e = dmi.get_end_address();
            auto size = e - s + 1; // +1 to include the last byte

            mem_regions.emplace(s, MemRegion{dmi.get_dmi_ptr(), s, size});
            mwr::log_info("DMI start: %lx, DMI end: %lx", s, e);

            backend::PythonTask task;
            task.py_funct = backend::Funct::SetDMI;
            task.arg = s;
            task_mailbox.submit(task);
            if(task.result != 0)
                mwr::log_info("Setting DMI pointer failed");
        }
    }
}

// Called from a coroutine
void PydrofoilCore::simulate(size_t cycles)
{        
    using clk = std::chrono::steady_clock;
    clk::time_point t0, t3;
    if(m_prof_on) {
        t0 = clk::now();
        if(m_prof.quanta)                       // the first call has no "previous exit"
            m_prof.systemc += t0 - m_last_exit;
    }

    backend::PythonTask task;
    task.py_funct = backend::Funct::Simulate;
    task.arg = cycles;

    // post(), not submit(): we can't just spin-wait for the response here,
    // because while the worker thread is inside pydrofoil_cpu_simulate() we
    // may need to service a non-DMI memory access
    task_mailbox.post(task);
    current_simtask = &task;

    try {
        int spins = 0;
        while(!task_mailbox.is_done()) {
            MemAccess* memtask = memtask_mailbox.try_take();
            if(memtask == nullptr) {
                backend::relax(spins);
                continue;
            }
            spins = 0;

            bool success = service_memtask(*memtask);
            if(!success)
                mwr::log_info("Memory access failed with address: %lx", memtask->addr);

            memtask->success = success;
            memtask_mailbox.complete();
        }
    } catch(...) {
        // When the exception propagates C++ starts unwinding the stack.
        // The issue is that python_worker_loop might still access the task (so the stack we are unwinding)!
        // Solution: finish this simulate step before throwing the exception
        stop_simtask();
        throw;
    }
    task_mailbox.wait_done(); // already done; this just resets the mailbox for the next call
    current_simtask = nullptr;

    size_t current_steps = task.result;
    bool early_return = current_steps > 0 && current_steps < cycles;

    n_cycles += current_steps;

    // hcheck for early exits
    if(check_htif_done())
        handle_guest_exit();
    else if(early_return)
        handle_breakpoint_hit();

    if(m_prof_on) {
        m_prof.quanta++;
        t3 = clk::now();
        m_prof.pydrofoil += task.t_end - task.t_start;
        m_prof.other   += (t3 - t0) - (task.t_end - task.t_start); // other = the whole simulate() - pydrofoil_sim
        m_last_exit = t3;
    }
}

// The calling thread keeps running until the next wait()
// then end_of_simulation() is called for every module
void PydrofoilCore::handle_guest_exit()
{
    mwr::log_info("Stop requested");
    vcml::request_stop();
}


bool PydrofoilCore::service_memtask(MemAccess& memtask)
{
    bool success = false;
    auto access = [&]() {
        if(memtask.type == MemTask::Read)
            success = data.read(memtask.addr, memtask.dest, memtask.size, vcml::SBI_NONE) == tlm::TLM_OK_RESPONSE;
        else if(memtask.type == MemTask::Write)
            success = (data.write(memtask.addr, &memtask.value, memtask.size, vcml::SBI_NONE) == tlm::TLM_OK_RESPONSE);
        else{ // CAS
            uint64_t prec_val = 0;
            uint64_t mask = memtask.size == 8 ? ~0ull : (1ull << (8 * memtask.size)) - 1; // the mask is either 64 or 32 ones

            success = data.read(memtask.addr, &prec_val, memtask.size, vcml::SBI_NONE) == tlm::TLM_OK_RESPONSE 
                      && ((prec_val & mask) == (memtask.expected & mask))
                      && data.write(memtask.addr, &memtask.value, memtask.size, vcml::SBI_NONE) == tlm::TLM_OK_RESPONSE;
        }
    };

    if(vcml::sc_is_async())
        vcml::sc_sync(access);
    else
        access();
    return success;
}


bool PydrofoilCore::check_htif_done()
{
    backend::PythonTask task;
    task.py_funct = backend::Funct::GetExit;
    task_mailbox.submit(task);
    return task.result != 0;
}


void PydrofoilCore::handle_breakpoint_hit()
{
    mwr::log_info("Breakpoint hit");
    size_t pc_val = 0;
    int reg_idx = core_arch.find_reg_idx("pc");

    read_reg_dbg(reg_idx, &pc_val, core_arch.word_size());
    notify_breakpoint_hit(pc_val);
}


bool PydrofoilCore::insert_breakpoint(vcml::u64 addr)
{
    backend::PythonTask task;
    task.py_funct = backend::Funct::SetBrkp;
    task.arg = addr;
    task_mailbox.submit(task);
    return task.result;
}


bool PydrofoilCore::remove_breakpoint(vcml::u64 addr)
{
    backend::PythonTask task;
    task.py_funct = backend::Funct::RemoveBrkp;
    task.arg = addr;
    task_mailbox.submit(task);
    return task.result;
}


// Called from a coroutine
vcml::u64 PydrofoilCore::cycle_count() const
{
    return n_cycles;
}

void PydrofoilCore::reset()
{
    // pydrofoil_cpu_reset(cpu);
}


void PydrofoilCore::set_insns_tick(vcml::u64 val)
{
    insns_per_tick = val;
}


void PydrofoilCore::set_verbosity(bool value)
{
    backend::PythonTask task;
    task.py_funct = backend::Funct::SetVerbosity;
    task.arg = (uint32_t) value;
    task_mailbox.submit(task);
}


void PydrofoilCore::python_worker_loop()
{
    std::unordered_map<backend::Funct, std::function<void(backend::PythonTask&)>> handlers = backend::create_handlers(
        *this);

    while(true) {
        backend::PythonTask& task = task_mailbox.take(); // spins until the caller side posts a request

        auto it = handlers.find(task.py_funct);
        if(it != handlers.end())
            it->second(task);

        task_mailbox.complete(); // unblocks the caller's wait_done()/is_done()

        if(stop_worker)
            break;
    }
}


void PydrofoilCore::stop_simtask()
{
    if(!current_simtask)
        return;

    while(!task_mailbox.is_done()) {
        MemAccess* memtask = memtask_mailbox.try_take();
        if(memtask == nullptr)
            continue;
        if(memtask->type == MemTask::Read)
            std::memset(memtask->dest, 0, memtask->size);
        memtask->success = true;
        memtask_mailbox.complete();
    }
    task_mailbox.wait_done();

    // simulate() never got to count this quantum
    n_cycles += current_simtask->result;
    current_simtask = nullptr;
}


void PydrofoilCore::set_dmi_preload(const vcml::range& rg) { 
    dmi_preload = rg; 
    has_dmi_preload = true;
}


void PydrofoilCore::end_of_simulation()
{
    // This is important so the the chain of events goes right:
    // 1. sc_join_async() waits until async thread (simulate) has finished
    // 2. the main SysC thread calls stop_simtask(), which then sees 
    //    current_simtask == nullptr and returns immediately (as it is supposed to)
    if(async)
        vcml::sc_join_async();

    stop_simtask();
    processor::end_of_simulation();
}


// At this point, the dmi cache should be empty, but lookup_dmi_ptr() grants us
// access to the dmi region, gives us back the pointer and creates and fills the
// dmi cache, so that check_for_dmi_regions() can give Pydrofoil the RAM ptr
void PydrofoilCore::end_of_elaboration()
{
    processor::end_of_elaboration();

    if(has_dmi_preload && use_dmi) {
        if(!data.lookup_dmi_ptr(dmi_preload, vcml::VCML_ACCESS_READ_WRITE))
            mwr::log_warn("no DMI for RAM at 0x%llx", (unsigned long long)dmi_preload.start);
        check_for_dmi_regions();
    }
}


void PydrofoilCore::before_end_of_elaboration()
{
    m_prof_on = profile;
    
    backend::PythonTask task;
    task.py_funct = backend::Funct::SetCb;
    task_mailbox.submit(task);

    // The model consults tohost on every access, not just at startup.
    if(htif_tohost.get() != 0) {
        backend::PythonTask htif_task;
        htif_task.py_funct = backend::Funct::SetHtifTohost;
        htif_task.arg = (uint64_t)htif_tohost.get();
        task_mailbox.submit(htif_task);
        mwr::log_info("HTIF tohost placed at 0x%lx", (unsigned long)htif_tohost.get());
    }

    task.py_funct = backend::Funct::SetExtClint;
    task.arg = uint64_t{1};
    task_mailbox.submit(task);

    task.py_funct = backend::Funct::SetIrqLines;
    task.arg = reinterpret_cast<uint64_t*>(&irq_lines);
    task_mailbox.submit(task);

    task.py_funct = backend::Funct::SetTickFreq;
    task.arg = insns_per_tick;
    task_mailbox.submit(task);

    task.py_funct = backend::Funct::SetHartId;
    task.arg = hart_id;
    task_mailbox.submit(task);
    VCML_ERROR_ON(task.result != 0, "hart %lu: setting mhartid failed", (unsigned long)hart_id);

    processor::before_end_of_elaboration();
}

} // namespace core