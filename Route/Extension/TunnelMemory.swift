import Darwin

struct TunnelMemory {
    let footprint: UInt64
    let peak: UInt64

    static func read() -> Self {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return Self(footprint: 0, peak: 0) }
        return Self(footprint: info.phys_footprint, peak: UInt64(clamping: info.ledger_phys_footprint_peak))
    }
}
