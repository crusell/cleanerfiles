import Foundation

#if canImport(Darwin)
    import Darwin

    /// Bytes of this process that are in physical memory.
    package func residentMemory() -> Int {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(task_self_trap(), task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        precondition(result == KERN_SUCCESS, "task_info failed")
        return Int(info.resident_size)
    }
#else
    #if canImport(Glibc)
        import Glibc
    #else
        import Musl
    #endif

    /// Bytes of this process that are in physical memory.
    package func residentMemory() -> Int {
        // The second field of statm is the resident set in pages.
        guard let data = try? FileHandle(forReadingFrom: URL(filePath: "/proc/self/statm")).readToEnd(),
            let pages = Int(String(decoding: data, as: UTF8.self).split(separator: " ").dropFirst().first ?? "")
        else { preconditionFailure("cannot read /proc/self/statm") }
        return pages * Int(sysconf(Int32(_SC_PAGESIZE)))
    }
#endif
