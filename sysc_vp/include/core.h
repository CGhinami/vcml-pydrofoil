/******************************************************************************
 *                                                                            *
 * Copyright 2026 Chiara Ghinami                                              *
 *                                                                            *
 * This software is licensed under the MIT license found in the               *
 * LICENSE file at the root directory of this source tree.                    *
 *                                                                            *
 ******************************************************************************/

#ifndef CORE_H
#define CORE_H

#include "vcml.h"
#include <systemc>
#include "python_tasks.h"
#include "pydrofoil_lib.h"
#include "mailbox.h"
#include <unordered_map>
#include "arch.h"

// FOrward declaration
namespace backend {
struct PythonTask;
}

namespace core {

enum : size_t {
    MEIP = 0,     // irq for machine-level external interrupts
    SEIP = 1,     // irq for supervisor-level external interrupts
    MTIP = 2,     // irq for machine timer interrupt pending
    MSIP = 3,     // irq for machine software interrupt pending
    NIRQ_LINES = 4
};

enum : size_t {
    MEIP_BIT = 11, // interrupt-pending bit for machine-level external interrupts
    SEIP_BIT = 9,   // interrupt-pending bit for supervisor-level external interrupts
    MTIP_BIT = 7,
    MSIP_BIT = 3
};

struct MemRegion {
    uint8_t* ptr;
    uint64_t start_addr;
    uint64_t size;
};

enum class MemTask { Read, Write, Cas };
struct MemAccess {
    MemTask type;
    uint64_t addr;
    size_t size;
    void* dest;            // for reads
    uint64_t value;        // for writes
    uint64_t expected;     // for cas
    bool success = false;  // written by the consumer (SystemC thread)
};

struct QuantumProfile {
    using dur = std::chrono::steady_clock::duration;
    uint64_t quanta = 0;
    dur pydrofoil{}, other{}, systemc{};
};

// lookup array, constexpr is needed for internal linkage
constexpr std::array<uint32_t, NIRQ_LINES> irq_to_mip_bit = {MEIP_BIT, SEIP_BIT, MTIP_BIT, MSIP_BIT};

class PydrofoilCore : public vcml::processor {
    public:
        // properties
        vcml::property<std::string> elf;
        vcml::property<std::string> arch_name;
        vcml::property<bool> verbosity;
        vcml::property<vcml::u64> htif_tohost; // some apps rely on this to control the ISS, when left at
                                            // 0 it keeps the default value (0x80001000)
        vcml::property<std::string> pylib_path; // path to the pydrofoil .so library
        vcml::property<bool> profile;                 // "profile", default false

        PydrofoilCore(const sc_core::sc_module_name& name, uint64_t hart_id);
        virtual ~PydrofoilCore();

        // Core-related fields
        const uint64_t hart_id;
        void* cpu;
        backend::PydrofoilLib lib;
        unsigned long int n_cycles;

        // DMI-related fields
        bool use_dmi;
        tlm::tlm_dmi dmi_cache;
        std::unordered_map<uint64_t, MemRegion> mem_regions;
        vcml::range dmi_preload;
        bool has_dmi_preload;
        void set_dmi_preload(const vcml::range& rg);

        // Memory access-related fields
        backend::Mailbox<MemAccess> memtask_mailbox;

        // Set pydrofoil timer frequency
        void set_insns_tick(vcml::u64 val);
        // profiling
        const QuantumProfile& get_profile() const { return m_prof; }
        bool prof_on() const { return m_prof_on; }

        // SysC simulation methods
        virtual void simulate(size_t cycles) override;
        virtual vcml::u64 cycle_count() const override;
        virtual void interrupt(size_t irq, bool set) override;
        virtual void reset() override;

        virtual bool write_reg_dbg(size_t reg, const void* buf, size_t len) override;
        virtual bool read_reg_dbg(size_t regno, void* buf, size_t len) override;
        virtual bool insert_breakpoint(vcml::u64 addr) override;
        virtual bool remove_breakpoint(vcml::u64 addr) override;

    private:        
        architecture::Model core_arch;

        // simulation fields
        backend::PythonTask* current_simtask;
        uint64_t insns_per_tick;

        // irq fields
        std::optional<bool> is_irq_pending;
        std::atomic<uint64_t> irq_lines{0};
        size_t irq_num;

        // python worked fields
        std::thread python_worker_thread;
        mutable backend::Mailbox<backend::PythonTask> task_mailbox;; // mutable is needed to relax the const-correctness compiler checks
        bool stop_worker;

        // profiling
        bool m_prof_on = false;                       // copy of the property, set at elaboration
        QuantumProfile m_prof;
        std::chrono::steady_clock::time_point m_last_exit;

        // methods for guest-requested stops
        bool check_htif_done();
        void handle_guest_exit();
        void stop_simtask();

        // helper methods
        void set_verbosity(bool value);
        void python_worker_loop();
        void check_for_dmi_regions();
        bool service_memtask(MemAccess& memtask);
        void handle_breakpoint_hit();

    protected:
        virtual void before_end_of_elaboration() override;
        virtual void end_of_elaboration() override;
        virtual void end_of_simulation() override;
};

} // namespace core

#endif
