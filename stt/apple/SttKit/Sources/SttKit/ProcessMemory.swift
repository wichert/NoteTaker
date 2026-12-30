import Darwin

/// This process's memory, for measurements (`apple-eval`, the app's measuring mode).
public enum ProcessMemory {
    /// The physical footprint now and its peak so far, in bytes (`task_vm_info`'s `phys_footprint`
    /// and `ledger_phys_footprint_peak`): what Activity Monitor shows as Memory, and what iOS
    /// holds against the app's memory limit. Mapped model files count only as far as they are
    /// resident and dirty. Zeros if the kernel doesn't answer.
    public static func footprint() -> (now: UInt64, peak: UInt64) {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return (0, 0) }
        // The kernel reads the two one after the other: the peak can be the older one.
        return (info.phys_footprint, max(info.phys_footprint, UInt64(info.ledger_phys_footprint_peak)))
    }

    /// ``footprint()`` in MB (2^20 bytes).
    public static func footprintMB() -> (now: Double, peak: Double) {
        let (now, peak) = footprint()
        return (Double(now) / 1_048_576, Double(peak) / 1_048_576)
    }
}

/// How this package was compiled, for measurements: a build without the optimizer is slower.
public enum BuildOptimization {
    /// Whether the optimizer was on (`-O`): `assert` runs only without it.
    public static let isOn: Bool = {
        var on = true
        assert({ on = false; return true }())
        return on
    }()
}
