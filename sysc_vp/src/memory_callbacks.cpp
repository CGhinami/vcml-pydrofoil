/******************************************************************************
 *                                                                            *
 * Copyright 2026 Chiara Ghinami                                              *
 *                                                                            *
 * This software is licensed under the MIT license found in the               *
 * LICENSE file at the root directory of this source tree.                    *
 *                                                                            *
 ******************************************************************************/

#include "memory_callbacks.h"
#include "core.h"
#include <cstring> // for memset

// C++ member functions cannot be used as callbacks, we need to define C-style functions
// (not member of the class), but they still need to get access to the class fields
// so we misuse the payload pointer to pass this as argument
int write_mem(void* cpu, uint64_t address, int size, uint64_t value, void* payload)
{
    auto core = reinterpret_cast<core::PydrofoilCore*>(payload);

    core::MemAccess memtask;

    memtask.type = core::MemTask::Write;
    memtask.addr = address;
    memtask.size = size;
    memtask.value = value;

    core->memtask_mailbox.submit(memtask);

    return memtask.success ? 0 : 1;
}

// The debug leads to a debug transaction avoid timig annotation --> no wait --> we dont have to be in a sc_thread
int read_mem(void* cpu, uint64_t address, int size, void* destination, void* payload)
{
    auto core = reinterpret_cast<core::PydrofoilCore*>(payload);

    core::MemAccess memtask;

    memtask.type = core::MemTask::Read;
    memtask.addr = address;
    memtask.size = size;
    memtask.dest = destination;

    core->memtask_mailbox.submit(memtask);

    return memtask.success ? 0 : 1;
}


int compare_and_swap(void* cpu, uint64_t address, int size, uint64_t value, uint64_t expected, void* payload){
    auto core = reinterpret_cast<core::PydrofoilCore*>(payload);

    core::MemAccess memtask;

    memtask.type = core::MemTask::Cas;
    memtask.addr = address;
    memtask.size = size;
    memtask.value = value;
    memtask.expected = expected;

    core->memtask_mailbox.submit(memtask);

    return memtask.success ? 0 : 1;
}
