// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// What the GPU's firmware needs to be told, and where each number comes from.
//
// The AGX firmware is handed three buffers of power-governor configuration
// before it starts. Some of it is a constant of the SoC — filter time constants,
// PID gains, the thermal zone — and some of it is this individual part: its
// binned voltages, how many cores were fused on, the revision of the silicon.
// m1n1 keeps the first kind in `rust/src/gpu/hw/t8103.rs` and works the second
// kind out at boot, and this is the same split: `GPUChipConfig` is the table,
// `GPUPowerConfig` is what a particular machine answers.
//
// Only t8103 is here. Another chip is a different table and, for some of them, a
// different set of fields — m1n1 does nothing for a chip it has no table for,
// and neither do we.
//
// The floats are bit patterns with the value in a comment rather than Swift
// literals. A literal would be converted at runtime, which is a floating-point
// instruction, which traps — see `SoftFloat` for why that is the whole point.

/// m1n1's `HWCONFIG` for t8103 (`rust/src/gpu/hw/t8103.rs`), field for field.
enum GPUChipConfig {
    static let chipID: UInt32 = 0x8103
    static let gpuCore: UInt32 = 11              // `GpuCore::G13G`
    static let numClusters: UInt32 = 1
    static let numDies: UInt32 = 1
    static let baseClockHz: UInt32 = 24_000_000

    // HwConfigA / HwConfigB: the fields that exist only to be copied through.
    static let unk87c: Int32 = -220
    static let unk8cc: UInt32 = 9880
    static let unkE24: UInt32 = 112
    static let unk454: UInt32 = 1
    static let unkAB8: UInt32 = 0x48
    static let unkABC: UInt32 = 0x8

    /// `shared1_tab`, 16 entries, and the value that follows it.
    static func shared1Table(_ index: Int) -> Int32 {
        switch index {
        case 1: return 0x7282
        case 2: return 0x50ea
        case 3: return 0x370a
        case 4: return 0x25be
        case 5: return 0x1c1f
        case 6: return 0x16fb
        default: return -1                       // 0, and 7 through 15
        }
    }
    static let shared1Count = 16
    static let shared1A4: UInt32 = 0xffff

    /// `shared2_tab`, 10 entries. Note the last two are 0, not -1.
    static func shared2Table(_ index: Int) -> Int32 {
        switch index {
        case 0: return 0x800
        case 1: return 0x1555
        case 8, 9: return 0
        default: return -1
        }
    }
    static let shared2Count = 10
    static let shared2Unk508: UInt32 = 0xc0_0007

    /// The one thermal zone this part has.
    static let powerZoneCount: UInt32 = 1
    static let powerZoneTarget: UInt32 = 30000
    static let powerZoneTargetOffset: UInt32 = 100
    static let powerZoneFilterTC: UInt32 = 6875

    static let globalUnk54: UInt16 = 0xffff
    static let fastSensorMask: UInt64 = 0x12
    static let fastSensorMaskAlt: UInt64 = 0x12
    static let fastDie0SensorPresent: UInt32 = 0x01
    static let fastDie0ReleaseTemp: UInt32 = 80
    static let fastDie0PropTargetDelta: UInt32 = 0

    static let avgPowerFilterTCms: UInt32 = 1000
    static let avgPowerMinDutyCycle: UInt32 = 40
    static let avgPowerTargetFilterTC: UInt32 = 125
    static let fenderIdleOffDelayMs: UInt32 = 40
    static let fwEarlyWakeTimeoutMs: UInt32 = 5
    static let idleOffDelayMs: UInt32 = 2
    static let perfBoostCEStep: UInt32 = 25
    static let perfBoostMinUtil: UInt32 = 100
    static let perfFilterDropThreshold: UInt32 = 0
    static let perfFilterTimeConstant: UInt32 = 5
    static let perfFilterTimeConstant2: UInt32 = 50
    static let perfIntegralMinClamp: UInt32 = 0
    static let perfResetIters: UInt32 = 6
    static let perfTargetUtilization: UInt32 = 85
    static let powerSamplePeriod: UInt32 = 8
    static let ppmFilterTimeConstantMs: UInt32 = 100
    static let pwrFilterTimeConstant: UInt32 = 313
    static let pwrIntegralMinClamp: UInt32 = 0
    static let pwrMinDutyCycle: UInt32 = 40
    static let seEngagementCriteria: Int32 = -1
    static let seFilterTimeConstant: UInt32 = 9
    static let seFilterTimeConstant1: UInt32 = 3
    static let seInactiveThreshold: UInt32 = 2500
    static let seResetCriteria: UInt32 = 50
    static let minSRAMMicrovolt: UInt32 = 850_000

    // The coefficients, as bits. The comment is the decimal m1n1 writes.
    static let one = SoftFloat(bits: 0x3f80_0000)                      // 1.0
    static let zero = SoftFloat(bits: 0x0000_0000)                     // 0.0
    static let thousand = SoftFloat(bits: 0x447a_0000)                 // 1000.0
    static let k65536 = SoftFloat(bits: 0x4780_0000)                   // 65536.0
    static let alpha = SoftFloat(bits: 0x3e4c_cccd)                    // 0.2
    static let alphaComplement = SoftFloat(bits: 0x3f4c_cccd)          // 0.8
    static let k95 = SoftFloat(bits: 0x42be_0000)                      // 95.0
    static let boostDivisor = SoftFloat(bits: 0x3f73_3333)             // 0.95
    static let hundred = SoftFloat(bits: 0x42c8_0000)                  // 100.0
    static let sramK = SoftFloat(bits: 0x3f82_8f5c)                    // 1.02
    static let avgPowerKiOnly = SoftFloat(bits: 0x40f0_0000)           // 7.5
    static let avgPowerKp = SoftFloat(bits: 0x4080_0000)               // 4.0
    static let fastDie0IntegralGain = SoftFloat(bits: 0x4348_0000)     // 200.0
    static let fastDie0ProportionalGain = SoftFloat(bits: 0x40a0_0000) // 5.0
    static let perfIntegralGain = SoftFloat(bits: 0x40fc_a970)         // 7.8956833
    static let perfIntegralGain2 = SoftFloat(bits: 0x3e4a_2121)        // 0.197392
    static let perfProportionalGain = SoftFloat(bits: 0x416b_53d1)     // 14.707963
    static let perfProportionalGain2 = SoftFloat(bits: 0x40db_53d0)    // 6.853981
    static let ppmKi = SoftFloat(bits: 0x42b7_0000)                    // 91.5
    static let ppmKp = SoftFloat(bits: 0x40dc_cccd)                    // 6.9
    static let pwrIntegralGain = SoftFloat(bits: 0x3ca5_9586)          // 0.0202129
    static let pwrProportionalGain = SoftFloat(bits: 0x40a9_0fdb)      // 5.2831855
    static let seKi = SoftFloat(bits: 0xc248_0000)                     // -50.0
    static let seKi1 = SoftFloat(bits: 0xc2c8_0000)                    // -100.0
    static let seKp = SoftFloat(bits: 0xc0a0_0000)                     // -5.0
    static let seKp1 = SoftFloat(bits: 0xc120_0000)                    // -10.0
    static let k8000 = SoftFloat(bits: 0x45fa_0000)                    // 8000.0
    /// m1n1's `calc_power_t8103`: the leakage this part would have with every
    /// core enabled, scaled by how many it actually has.
    static let coreLeakBase = SoftFloat(bits: 0x447a_0000)             // 1000.0
    static let sramLeakBase = SoftFloat(bits: 0x4234_0000)             // 45.0
    static let fullCoreCount: UInt32 = 8
}

/// What this particular machine answers: m1n1's `PwrConfig` plus `GpuIdConfig`,
/// which between them are everything in the init data that is not a constant of
/// the SoC.
///
/// The perf states are the same ones `FDTGPU.setPerformanceStates` writes into
/// the tree, and the power figures are the same `volt * scale * 100` — so if one
/// of the two is wrong, both are, which is a useful thing to have arranged.
struct GPUPowerConfig {
    /// Up to eight states, one (frequency, power) pair each, and up to eight
    /// per-cluster voltages per state. A fixed array rather than a list because
    /// this runs where there is no allocator; the machine has seven states and
    /// one cluster.
    static let maxStates = 16
    static let maxClusters = 8

    var stateCount = 0
    var clusterCount = 1
    var frequencyHz = FixedArray16()
    var powerMilliwatts = FixedArray16()
    /// `voltages[state * maxClusters + cluster]`, in millivolts.
    var voltageMillivolts = FixedArray128()

    /// The lowest state the governor is allowed to settle at. ADT
    /// `gpu-perf-base-pstate`, 1 on this machine.
    var basePState: UInt32 = 1
    /// The highest, which is simply the last one: `count - 1`.
    var maxPState: UInt32 = 0

    var maxPowerMilliwatts: UInt32 = 0
    var maxFrequencyMHz: UInt32 = 0

    /// From the hardware, once the block is powered: `id_version >> 8` mapped
    /// through m1n1's revision table, the core count, and the TTB the UAT was
    /// given in Apple's tree.
    var gpuRevision: UInt32 = 0
    var coreCount: UInt32 = 0
    var uatTTBBase: UInt64 = 0

    /// Leakage, per cluster. On t8103 these are the only two values m1n1
    /// computes with hardware floats rather than its own: `1000.0` and `45.0`
    /// scaled by `cores / 8.0`, which is exact for every core count that can
    /// occur, so integer arithmetic reaches the same bits.
    var coreLeak = FixedArray8Float()
    var sramLeak = FixedArray8Float()

    func voltage(state: Int, cluster: Int) -> UInt32 {
        voltageMillivolts[state * Self.maxClusters + cluster]
    }
}

/// Small fixed-size arrays, because this runs with no allocator and Swift has
/// no fixed-size array type yet. Three sizes is all the init data needs.
struct FixedArray8Float {
    private var storage = (SoftFloat.zero, SoftFloat.zero, SoftFloat.zero, SoftFloat.zero,
                           SoftFloat.zero, SoftFloat.zero, SoftFloat.zero, SoftFloat.zero)
    subscript(index: Int) -> SoftFloat {
        get {
            withUnsafeBytes(of: storage) { raw in
                guard index >= 0, index < 8 else { return SoftFloat.zero }
                return SoftFloat(bits: raw.loadUnaligned(fromByteOffset: index * 4, as: UInt32.self))
            }
        }
        set {
            withUnsafeMutableBytes(of: &storage) { raw in
                guard index >= 0, index < 8 else { return }
                raw.storeBytes(of: newValue.bits, toByteOffset: index * 4, as: UInt32.self)
            }
        }
    }
}

struct FixedArray16 {
    private var storage = (UInt32(0), UInt32(0), UInt32(0), UInt32(0),
                           UInt32(0), UInt32(0), UInt32(0), UInt32(0),
                           UInt32(0), UInt32(0), UInt32(0), UInt32(0),
                           UInt32(0), UInt32(0), UInt32(0), UInt32(0))
    subscript(index: Int) -> UInt32 {
        get {
            withUnsafeBytes(of: storage) { raw in
                guard index >= 0, index < 16 else { return 0 }
                return raw.loadUnaligned(fromByteOffset: index * 4, as: UInt32.self)
            }
        }
        set {
            withUnsafeMutableBytes(of: &storage) { raw in
                guard index >= 0, index < 16 else { return }
                raw.storeBytes(of: newValue, toByteOffset: index * 4, as: UInt32.self)
            }
        }
    }
}

struct FixedArray128 {
    private var storage = (FixedArray16(), FixedArray16(), FixedArray16(), FixedArray16(),
                           FixedArray16(), FixedArray16(), FixedArray16(), FixedArray16())
    subscript(index: Int) -> UInt32 {
        get {
            withUnsafeBytes(of: storage) { raw in
                guard index >= 0, index < 128 else { return 0 }
                return raw.loadUnaligned(fromByteOffset: index * 4, as: UInt32.self)
            }
        }
        set {
            withUnsafeMutableBytes(of: &storage) { raw in
                guard index >= 0, index < 128 else { return }
                raw.storeBytes(of: newValue, toByteOffset: index * 4, as: UInt32.self)
            }
        }
    }
}

extension GPUPowerConfig {
    /// The fraction of leakage that is not in the cores, so does not scale with
    /// how many of them this part has. m1n1's `adjust_leakage` call sites.
    static let uncoreCoreFraction = SoftFloat(bits: 0x3df5_c28f)       // 0.12
    static let uncoreSRAMFraction = SoftFloat(bits: 0x3e4c_cccd)       // 0.2

    /// Everything the init data needs, out of Apple's tree and three registers.
    ///
    /// nil when this is not a machine we have the numbers for — another chip,
    /// or a tree whose `sgx` node does not describe seven perf states, which is
    /// what m1n1's t8103 power table is shaped for. m1n1 bails in the same
    /// places.
    static func read<E: MachineEnvironment>(_ adt: ADT, environment: E) -> GPUPowerConfig? {
        guard let chosen = adt.node(atPath: "/chosen"),
              adt.property(chosen, "chip-id")?.u32 == GPUChipConfig.chipID,
              let sgx = adt.node(atPath: "/arm-io/sgx"),
              let count = adt.property(sgx, "perf-state-count")?.u32,
              let tables = adt.property(sgx, "perf-state-table-count")?.u32,
              let states = adt.property(sgx, "perf-states"),
              let ttb = adt.property(sgx, "gpu-region-base")?.u64,
              tables == 1, count == FDTGPU.powerScaleCount,
              states.length == Int(count) * Int(tables) * 8 else { return nil }

        var out = GPUPowerConfig()
        out.stateCount = Int(count)
        out.clusterCount = Int(GPUChipConfig.numClusters)
        out.uatTTBBase = ttb
        // m1n1 reads `gpu-perf-base-pstate` and falls back to 1. (The two
        // machines it overrides to 3 are a Mac mini and a Studio, neither of
        // which is a t8103 laptop.)
        out.basePState = adt.property(sgx, "gpu-perf-base-pstate")?.u32 ?? 1
        out.maxPState = count - 1

        for i in 0..<Int(count) {
            guard let frequency = states.u32(at: i * 2),
                  let volt = states.u32(at: i * 2 + 1),
                  let scale = FDTGPU.powerScale(i) else { return nil }
            out.frequencyHz[i] = frequency
            // The same `volt * scale * 100` microwatts the tree gets, then to
            // milliwatts the way m1n1 does it — in that order, because the
            // truncation is part of the answer.
            out.powerMilliwatts[i] = (volt * scale * 100) / 1000
            for table in 0..<Int(tables) {
                guard let v = states.u32(at: (i + table * Int(count)) * 2 + 1) else { return nil }
                out.voltageMillivolts[i * maxClusters + table] = v
            }
            out.maxPowerMilliwatts = max(out.maxPowerMilliwatts, out.powerMilliwatts[i])
            out.maxFrequencyMHz = max(out.maxFrequencyMHz, frequency / 1_000_000)
        }

        // Which part this is. Power the block on first, exactly as m1n1's
        // `get_core_counts` does: an unpowered read here is a data abort, so
        // skipping this does not give a wrong answer, it halts the machine.
        // Whether it happened to be on already depends on what ran before us,
        // which is not something to rely on.
        guard environment.powerOn("sgx") else { return nil }
        guard let base = registerBase(adt),
              let idVersion = environment.register32(at: base + 0xd0_4000),
              let cores = environment.register32(at: base + 0xd0_4010),
              let revision = revisionID(from: (idVersion >> 8) & 0xff) else { return nil }
        out.gpuRevision = revision
        out.coreCount = cores & 0xff

        // The core-enable mask decides the leakage, which scales with how many
        // cores this part actually got.
        guard let mask = environment.register32(at: base + 0xd0_1500) else { return nil }
        let enabled = UInt32((mask & ((1 << GPUChipConfig.fullCoreCount) - 1)).nonzeroBitCount)
        out.coreLeak[0] = adjustLeakage(GPUChipConfig.coreLeakBase, cores: enabled,
                                        uncoreFraction: uncoreCoreFraction)
        out.sramLeak[0] = adjustLeakage(GPUChipConfig.sramLeakBase, cores: enabled,
                                        uncoreFraction: uncoreSRAMFraction)
        return out
    }

    /// m1n1's `adjust_leakage`: the part of the leakage that lives in the cores
    /// scales with how many are fused on; the rest does not.
    ///
    /// m1n1 does this one in *hardware* floats, in C, because it runs before
    /// the Rust half. We cannot — an FP instruction traps here — so it goes
    /// through `SoftFloat`, whose rounding is not the same. For a part with
    /// every core enabled the scale is exactly 1 and the two agree exactly,
    /// which is this machine and is what the test pins. For a binned part the
    /// last bit of two coefficients may differ from m1n1's; that is a real
    /// difference and is written down rather than hidden.
    static func adjustLeakage(_ value: SoftFloat, cores: UInt32,
                              uncoreFraction: SoftFloat) -> SoftFloat {
        let uncore = value * uncoreFraction
        let core = value - uncore
        return uncore + (SoftFloat(cores) / SoftFloat(GPUChipConfig.fullCoreCount)) * core
    }

    /// m1n1's `raw_rev_to_id`, which turns the silicon's own revision number
    /// into the index the firmware wants.
    static func revisionID(from raw: UInt32) -> UInt32? {
        switch raw {
        case 0x00: return 1                  // A0
        case 0x01: return 2                  // A1
        case 0x10: return 3                  // B0
        case 0x11: return 4                  // B1
        case 0x20: return 5                  // C0
        case 0x21: return 6                  // C1
        default: return nil                  // a revision m1n1 has no name for
        }
    }

    /// `/arm-io/sgx` `reg[0]`, resolved through `/arm-io`'s ranges. The raw
    /// value is not an address — reading it is an external abort that looks
    /// exactly like reading a powered-down block, so it tells you nothing about
    /// which mistake you made. It cost two hardware runs; see doc/hardware.md.
    static func registerBase(_ adt: ADT) -> UInt64? {
        guard let armIO = adt.node(atPath: "/arm-io"),
              let sgx = adt.node(atPath: "/arm-io/sgx"),
              let reg = adt.property(sgx, "reg")?.u64 else { return nil }
        return adt.resolve(reg, through: armIO)
    }
}
