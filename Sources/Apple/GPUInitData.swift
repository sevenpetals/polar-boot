// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

// Filling the GPU firmware's three init-data buffers.
//
// m1n1 builds these in `rust/src/gpu/initdata.rs` out of `#[repr(C)]` structs.
// We do not have the structs — `GPUInitDataLayout` has their offsets instead,
// generated from m1n1's own `construct` model — so this writes into a zeroed
// region by offset. That turns out to be the better shape anyway: the buffers
// are memset first, so only the fields m1n1 actually writes need any code, and
// that is 262 of the 6,790 fields in the three layouts.
//
// The values must come out bit for bit identical to m1n1's, because the AGX
// driver hands them to firmware that was calibrated against them. So the
// coefficients go through `SoftFloat`, which is m1n1's deliberately
// non-IEEE754 arithmetic, and the acceptance test is a byte comparison against
// m1n1's own buffers as dumped off this machine.
//
// Only the t8103 / firmware 13.5 combination is here, which is the one
// `GPUInitDataLayout` is generated for. m1n1's version gates are resolved rather
// than carried: `V13_5` satisfies `V >= V13_0B4` and `V >= V13_3`, and `G13G`
// fails `G >= G14X`, so each gated block is either written out plainly or left
// out with a note. The ones left out are noted where they would have been,
// because "m1n1 does this and we do not" is the kind of thing that should not be
// invisible.
//
// A handful of m1n1's writes are missing here on purpose, and the layout table
// is why: it carries only the fields m1n1 left non-zero, so a field it fills
// with a zero from this chip's table has no offset to write to. On t8103 that is
// `pwr_integral_min_clamp`, `perf_filter_drop_threshold`,
// `perf_integral_min_clamp` and `fast_die0_prop_tgt_delta`, all of which are 0
// in `HWCONFIG`. Writing a zero into a zeroed buffer is not a write. On a chip
// whose table has a value there, the generator would emit the offset and this
// would have to grow a line — which is the same as saying the table is per-chip,
// and it is.

/// A bounds-checked cursor over one of the three buffers. Every write names an
/// offset from `GPUInitDataLayout`, so a wrong offset is a wrong field rather
/// than a wild store.
struct GPUBuffer {
    let base: UnsafeMutableRawPointer
    let size: Int

    init(_ base: UnsafeMutableRawPointer, size: Int) {
        self.base = base
        self.size = size
    }

    private func room(_ offset: Int, _ width: Int) -> Bool {
        offset >= 0 && offset &+ width <= size
    }

    func u16(_ offset: Int, _ value: UInt16) {
        guard room(offset, 2) else { return }
        base.storeBytes(of: value, toByteOffset: offset, as: UInt16.self)
    }

    func u32(_ offset: Int, _ value: UInt32) {
        guard room(offset, 4) else { return }
        base.storeBytes(of: value, toByteOffset: offset, as: UInt32.self)
    }

    func i32(_ offset: Int, _ value: Int32) {
        u32(offset, UInt32(bitPattern: value))
    }

    func u64(_ offset: Int, _ value: UInt64) {
        guard room(offset, 8) else { return }
        // Unaligned: several of these sit at 4 mod 8 in the layout.
        base.storeBytes(of: UInt32(truncatingIfNeeded: value), toByteOffset: offset, as: UInt32.self)
        base.storeBytes(of: UInt32(truncatingIfNeeded: value >> 32),
                        toByteOffset: offset + 4, as: UInt32.self)
    }

    func float(_ offset: Int, _ value: SoftFloat) {
        u32(offset, value.bits)
    }

    /// `Array::new([0xff; 16])` and friends.
    func fill(_ offset: Int, count: Int, with byte: UInt8) {
        guard room(offset, count) else { return }
        for i in 0..<count {
            base.storeBytes(of: byte, toByteOffset: offset + i, as: UInt8.self)
        }
    }

    func zero() {
        for i in 0..<size { base.storeBytes(of: UInt8(0), toByteOffset: i, as: UInt8.self) }
    }
}

enum GPUInitData {
    /// m1n1's `hwdata_a`: the power governor's whole configuration, and the
    /// largest of the three.
    static func fillHWDataA(_ out: GPUBuffer, power: GPUPowerConfig) {
        typealias L = HWDataALayout
        let cfg = GPUChipConfig.self

        // The derived quantities, in m1n1's order and with its integer
        // truncation, which several of these depend on: 100/8 is 12, not 12.5.
        let periodMs = cfg.powerSamplePeriod
        let periodSeconds = SoftFloat(periodMs) / cfg.thousand
        let ppmFilterTCPeriods = cfg.ppmFilterTimeConstantMs / periodMs
        let ppmFilterTCMsRounded = ppmFilterTCPeriods * periodMs
        let ppmFilterA = cfg.one / SoftFloat(ppmFilterTCPeriods)
        let perfFilterA = cfg.one / SoftFloat(cfg.perfFilterTimeConstant)
        let perfFilterA2 = cfg.one / SoftFloat(cfg.perfFilterTimeConstant2)
        let avgPowerTargetFilterA = cfg.one / SoftFloat(cfg.avgPowerTargetFilterTC)
        let avgPowerFilterTCPeriods = cfg.avgPowerFilterTCms / periodMs
        let avgPowerFilterTCMsRounded = avgPowerFilterTCPeriods * periodMs
        let avgPowerFilterA = cfg.one / SoftFloat(avgPowerFilterTCPeriods)
        let pwrFilterA = cfg.one / SoftFloat(cfg.pwrFilterTimeConstant)

        let basePState = power.basePState
        let basePStateScaled = 100 * basePState
        let maxPState = power.maxPState
        let maxPStateScaled = 100 * maxPState
        let boostPStateCount = maxPState - basePState

        let baseClockKHz = cfg.baseClockHz / 1000
        // `pwr_sample_period_aic_clks` is None on this chip, so the coarse
        // figure is the one that lands.
        let clocksPerPeriodCoarse = baseClockKHz * cfg.powerSamplePeriod
        let clocksPerPeriod = clocksPerPeriodCoarse

        let seFilterA = cfg.one / SoftFloat(cfg.seFilterTimeConstant)
        let seFilter1A = cfg.one / SoftFloat(cfg.seFilterTimeConstant1)

        out.u32(L.clocksPerPeriod, clocksPerPeriod)
        out.u32(L.clocksPerPeriod2, clocksPerPeriod)
        out.u32(L.pwrStatus, 4)
        out.float(L.unk10, cfg.one)
        out.u32(L.actualPstate, 1)
        out.u32(L.tgtPstate, 1)
        out.u32(L.basePstateScaled, basePStateScaled)
        out.u32(L.unk40, 1)
        out.u32(L.maxPstateScaled, maxPStateScaled)
        out.u32(L.minPstateScaled, 100)
        out.u32(L.unk64c, 625)
        out.float(L.pwrFilterANeg, cfg.one - pwrFilterA)
        out.float(L.pwrFilterA, pwrFilterA)
        out.float(L.pwrIntegralGain, cfg.pwrIntegralGain)
        out.float(L.maxPower1, SoftFloat(power.maxPowerMilliwatts))
        out.float(L.pwrProportionalGain, cfg.pwrProportionalGain)
        out.float(L.pwrPstateRelatedK,
                  -(SoftFloat(maxPStateScaled) / SoftFloat(power.maxPowerMilliwatts)))
        out.i32(L.pwrPstateMaxDcOffset, Int32(cfg.pwrMinDutyCycle) - Int32(maxPStateScaled))
        out.u32(L.maxPstateScaled2, maxPStateScaled)
        out.u32(L.maxPower2, power.maxPowerMilliwatts)
        out.u32(L.maxPstateScaled3, maxPStateScaled)
        out.u32(L.ppmFilterTcPeriodsX4, ppmFilterTCPeriods * 4)
        out.float(L.ppmFilterANeg, cfg.one - ppmFilterA)
        out.float(L.ppmFilterA, ppmFilterA)
        out.float(L.ppmKiDt, cfg.ppmKi * periodSeconds)
        out.float(L.unk6fc, cfg.k65536)
        out.float(L.ppmKp, cfg.ppmKp)
        out.u32(L.pwrMinDutyCycle, cfg.pwrMinDutyCycle)
        out.u32(L.maxPstateScaled4, maxPStateScaled)
        // unk_71c and cur_power_mw_2 are written as zero, which they already are.
        out.u32(L.maxPower3, power.maxPowerMilliwatts)
        out.u32(L.ppmFilterTcMs, cfg.ppmFilterTimeConstantMs)
        out.u32(L.ppmFilterTcClks, ppmFilterTCMsRounded * baseClockKHz)

        out.u32(L.perfTgtUtilization, cfg.perfTargetUtilization)
        out.u32(L.perfBoostMinUtil, cfg.perfBoostMinUtil)
        out.u32(L.perfBoostCeStep, cfg.perfBoostCEStep)
        out.u32(L.perfResetIters, cfg.perfResetIters)
        out.u32(L.unk774, 6)
        out.u32(L.unk778, 1)
        out.float(L.perfFilterANeg, cfg.one - perfFilterA)
        out.float(L.perfFilterA2Neg, cfg.one - perfFilterA2)
        out.float(L.perfFilterA, perfFilterA)
        out.float(L.perfFilterA2, perfFilterA2)
        out.float(L.perfKi, cfg.perfIntegralGain)
        out.float(L.perfKi2, cfg.perfIntegralGain2)
        out.float(L.unk79c, cfg.k95)
        out.float(L.perfKp, cfg.perfProportionalGain)
        out.float(L.perfKp2, cfg.perfProportionalGain2)
        out.float(L.boostStateUnkK, SoftFloat(boostPStateCount) / cfg.boostDivisor)
        out.u32(L.basePstateScaled2, basePStateScaled)
        out.u32(L.maxPstateScaled5, maxPStateScaled)
        out.u32(L.basePstateScaled3, basePStateScaled)
        out.u32(L.perfTgtUtilization2, cfg.perfTargetUtilization)
        out.u32(L.basePstateScaled4, basePStateScaled)
        out.float(L.unk7fc, cfg.k65536)
        out.float(L.pwrMinDutyCycle2, SoftFloat(cfg.pwrMinDutyCycle))
        out.float(L.maxPstateScaled6, SoftFloat(maxPStateScaled))
        out.u32(L.maxFreqMhz, power.maxFrequencyMHz)
        out.u32(L.pwrMinDutyCycle3, cfg.pwrMinDutyCycle)
        out.float(L.minPstateScaled4, cfg.hundred)
        out.u32(L.maxPstateScaled7, maxPStateScaled)
        out.float(L.unkAlphaNeg, cfg.alphaComplement)
        out.float(L.unkAlpha, cfg.alpha)
        out.u64(L.fastDie0SensorMask64, cfg.fastSensorMask)
        // fast_die1_sensor_mask is `G >= G14X` only.
        out.u32(L.fastDie0ReleaseTempCc, 100 * cfg.fastDie0ReleaseTemp)
        out.i32(L.unk87c, cfg.unk87c)
        out.u32(L.unk880, 0x4)
        out.float(L.unk894, cfg.one)

        out.float(L.fastDie0KiDt, cfg.fastDie0IntegralGain * periodSeconds)
        out.float(L.unk8a8, cfg.k65536)
        out.float(L.fastDie0Kp, cfg.fastDie0ProportionalGain)
        out.u32(L.pwrMinDutyCycle4, cfg.pwrMinDutyCycle)
        out.u32(L.maxPstateScaled8, maxPStateScaled)
        out.u32(L.maxPstateScaled9, maxPStateScaled)
        out.u32(L.unk8cc, cfg.unk8cc)
        out.u32(L.maxPstateScaled10, maxPStateScaled)
        out.u32(L.maxPstateScaled11, maxPStateScaled)
        out.u32(L.unkC2c, 1)
        out.u32(L.powerZoneCount, cfg.powerZoneCount)
        out.u32(L.maxPower4, power.maxPowerMilliwatts)
        out.u32(L.maxPower5, power.maxPowerMilliwatts)
        out.u32(L.maxPower6, power.maxPowerMilliwatts)
        out.float(L.avgPowerTargetFilterANeg, cfg.one - avgPowerTargetFilterA)
        out.float(L.avgPowerTargetFilterA, avgPowerTargetFilterA)
        out.u32(L.avgPowerTargetFilterTcX4, 4 * cfg.avgPowerTargetFilterTC)
        out.u32(L.avgPowerTargetFilterTcXperiod, periodMs * cfg.avgPowerTargetFilterTC)
        out.u32(L.avgPowerTargetFilterTcClks,
                periodMs * cfg.avgPowerTargetFilterTC * baseClockKHz)
        out.u32(L.avgPowerFilterTcPeriodsX4, 4 * avgPowerFilterTCPeriods)
        out.float(L.avgPowerFilterANeg, cfg.one - avgPowerFilterA)
        out.float(L.avgPowerFilterA, avgPowerFilterA)
        out.float(L.avgPowerKiDt, cfg.avgPowerKiOnly * periodSeconds)
        out.float(L.unkD20, cfg.k65536)
        out.float(L.avgPowerKp, cfg.avgPowerKp)
        out.u32(L.avgPowerMinDutyCycle, cfg.avgPowerMinDutyCycle)
        out.u32(L.maxPstateScaled12, maxPStateScaled)
        out.u32(L.maxPstateScaled13, maxPStateScaled)
        out.float(L.maxPower7, SoftFloat(power.maxPowerMilliwatts))
        out.u32(L.maxPower8, power.maxPowerMilliwatts)
        out.u32(L.avgPowerFilterTcMs, cfg.avgPowerFilterTCms)
        out.u32(L.avgPowerFilterTcClks, avgPowerFilterTCMsRounded * baseClockKHz)
        out.u32(L.maxPstateScaled14, maxPStateScaled)

        // m1n1's `unk_e10_0`, the whole of which is `V >= V13_0B4`.
        out.u32(L.unkE100Unk38, 4)
        out.u32(L.unkE100Unk3c, 8000)
        out.u32(L.unkE100GpuSeInactiveThreshold, cfg.seInactiveThreshold)
        out.i32(L.unkE100GpuSeEngagementCriteria, cfg.seEngagementCriteria)
        out.u32(L.unkE100GpuSeResetCriteria, cfg.seResetCriteria)
        out.u32(L.unkE100Unk54, 50)
        out.u32(L.unkE100Unk58, 0x1)
        out.float(L.unkE100GpuSeFilterANeg, cfg.one - seFilterA)
        out.float(L.unkE100GpuSeFilter1ANeg, cfg.one - seFilter1A)
        out.float(L.unkE100GpuSeFilterA, seFilterA)
        out.float(L.unkE100GpuSeFilter1A, seFilter1A)
        out.float(L.unkE100GpuSeKiDt, cfg.seKi * periodSeconds)
        out.float(L.unkE100GpuSeKi1Dt, cfg.seKi1 * periodSeconds)
        out.float(L.unkE100Unk7c, cfg.k65536)
        out.float(L.unkE100GpuSeKp, cfg.seKp)
        out.float(L.unkE100GpuSeKp1, cfg.seKp1)
        out.u32(L.unkE100Unk8c, 100)          // 40 below V13_3
        out.u32(L.unkE100MaxPstateScaled1, maxPStateScaled)
        out.float(L.unkE100Unk9c, cfg.k8000)
        out.u32(L.unkE100UnkA0, 1400)
        out.u32(L.unkE100GpuSeFilterTimeConstantMs, cfg.seFilterTimeConstant * periodMs)
        out.u32(L.unkE100GpuSeFilterTimeConstant1Ms, cfg.seFilterTimeConstant1 * periodMs)
        out.u64(L.unkE100GpuSeFilterTimeConstantClks,
                UInt64(cfg.seFilterTimeConstant * clocksPerPeriodCoarse))
        out.u64(L.unkE100GpuSeFilterTimeConstant1Clks,
                UInt64(cfg.seFilterTimeConstant1 * clocksPerPeriodCoarse))
        out.float(L.unkE100UnkC4, cfg.k65536)
        out.float(L.unkE100Unk114, cfg.k65536)
        out.u32(L.unkE100Unk124, 40)
        out.u32(L.unkE100MaxPstateScaled2, maxPStateScaled)

        out.u64(L.fastDie0SensorMask642, cfg.fastSensorMask)
        out.u32(L.unkE24, cfg.unkE24)
        out.u32(L.unkE28, 1)
        out.u64(L.fastDie0SensorMask64Alt, cfg.fastSensorMaskAlt)
        // fast_die0_sensor_present is `V < V13_0B4` only.
        out.u32(L.unk163c, 1)
        out.u32(L.unk3ce8, 1)

        // t81xx_data is `V < V13_3` and so writes nothing here; hw_shared3 has
        // an empty table on this chip and likewise writes nothing.
        hwShared1(out, table: L.hws1Table, unkA4: L.hws1UnkA4)
        hwShared2(out, table: L.hws2Table, unk28: L.hws2Unk28, unk508: L.hws2Unk508)

        // `sram_k` in m1n1, one per perf state.
        for i in 0..<min(power.stateCount, 16) {
            out.float(L.unk74 + i * 4, cfg.sramK)
        }
        for i in 0..<min(Int(power.clusterCount), 8) {
            out.float(L.unk3cf4 + i * 4, power.coreLeak[i])
            out.float(L.unk3d14 + i * 4, power.sramLeak[i])
        }
        // unk_coef_a/b are empty on this chip, and the CS/AFR leakages are for
        // parts that have those blocks. Neither writes anything here.

        // The one thermal zone.
        out.u32(L.powerZones0Target, cfg.powerZoneTarget)
        out.u32(L.powerZones0TargetOff, cfg.powerZoneTarget - cfg.powerZoneTargetOffset)
        out.u32(L.powerZones0FilterTcX4, 4 * cfg.powerZoneFilterTC)
        out.u32(L.powerZones0FilterTcXperiod, periodMs * cfg.powerZoneFilterTC)
        let zoneFilterA = cfg.one / SoftFloat(cfg.powerZoneFilterTC)
        out.float(L.powerZones0FilterTcInv, zoneFilterA)
        out.float(L.powerZones0FilterTcNeginv, cfg.one - zoneFilterA)
        out.u32(L.powerZones0Unk10, 1_320_000_000)
    }

    /// m1n1's `hwdata_b`: which part this is, and the perf-state tables the
    /// firmware's governor steps through.
    static func fillHWDataB(_ out: GPUBuffer, power: GPUPowerConfig) {
        typealias L = HWDataBLayout
        let cfg = GPUChipConfig.self

        // The user address-space map. `unk_0`, `unk_10`, `num_pstates`,
        // `min_sram_volt`, `unk_ab8`, `unk_abc` and `unk_ac0` are all
        // `V < V13_0B4` and so are not here.
        out.u64(L.unk8, 0x14_0000_0000)
        out.u64(L.unk18, 0xffc0_0000)
        // The UAT's spare page, two pages below the top of the user range:
        // `(1 << 39) - 2 * 16K`. m1n1 spells it out of the same two constants.
        out.u64(L.unk30, (1 << 39) - 2 * 16384)
        out.u64(L.timestampRegionBase, 0xffff_ffae_1000_0000)

        out.u32(L.chipId, cfg.chipID)
        out.u32(L.unk454, cfg.unk454)
        out.u32(L.unk458, 0x1)
        out.u32(L.unk460, 0x1)
        out.u32(L.unk464, 0x1)
        out.u32(L.unk468, 0x1)
        out.u32(L.unk47c, 0x1)
        out.u32(L.unk484, 0x1)
        out.u32(L.unk48c, 0x1)
        out.u32(L.baseClockKhz, cfg.baseClockHz / 1000)
        out.u32(L.powerSamplePeriod, cfg.powerSamplePeriod)
        out.u32(L.unk49c, 0x1)
        out.u32(L.unk4a0, 0x1)
        out.u32(L.unk4a4, 0x1)
        out.u32(L.unk4c0, 0x1f)
        out.u32(L.unk4f0, 0x1)
        out.u32(L.unk4f4, 0x1)
        out.u32(L.unk504, 0x31)
        out.u32(L.unk524, 0x1)                    // use_secure_cache_flush
        out.u32(L.numFrags, power.coreCount * cfg.numClusters)
        out.u32(L.unk554, 0x1)
        out.u64(L.gpuRegionBase, power.uatTTBBase)
        out.u32(L.gpuCore, cfg.gpuCore)
        out.u32(L.gpuRev, power.gpuRevision)
        out.u32(L.numCores, power.coreCount * cfg.numClusters)
        out.u32(L.maxPstate, power.maxPState)

        // 0x0, 0xf, 0x3f, 0x3f below V13_0B4.
        out.u32(L.unkAe4, 0x0)
        out.u32(L.unkAe4 + 4, 0x3)
        out.u32(L.unkAe4 + 8, 0x7)
        out.u32(L.unkAe4 + 12, 0x7)
        out.u32(L.unkB10, 0x1)
        out.u32(L.unkB24, 0x1)
        out.u32(L.unkB28, 0x1)
        out.u32(L.unkB2c, 0x1)
        out.u32(L.unkB380, 1)
        out.u32(L.unkB384, 1)
        out.fill(L.unkB38, count: 48, with: 0xff)  // `[0xffffffff; 12]`
        out.u32(L.unkC3c, 0x1a)                    // 0x19 below V13_3
        for i in 0..<16 {                          // `V >= V13_3`
            out.u32(L.unkArr0 + i * 4, UInt32(i))
        }

        // The p-state tables. Every cluster gets the same voltage here because
        // this chip has one; m1n1 pads the rest of each row from its first
        // entry, which is why all eight columns match.
        let voltageStride = L.voltages1 - L.voltages0
        let basePState = Int(power.basePState)
        let baseFrequency = power.frequencyHz[basePState]
        let maxFrequency = power.frequencyHz[Int(power.maxPState)]
        let boostSpan = (maxFrequency - baseFrequency) / 100
        for i in 0..<power.stateCount {
            out.u32(L.frequencies + i * 4, power.frequencyHz[i] / 1_000_000)
            let millivolts = power.voltage(state: i, cluster: 0)
            let sram = max(millivolts, cfg.minSRAMMicrovolt / 1000)
            for cluster in 0..<8 {
                let volts = cluster < Int(power.clusterCount)
                    ? power.voltage(state: i, cluster: cluster) : millivolts
                out.u32(L.voltages0 + i * voltageStride + cluster * 4, volts)
                out.u32(L.voltagesSram0 + i * voltageStride + cluster * 4,
                        cluster < Int(power.clusterCount)
                            ? max(volts, cfg.minSRAMMicrovolt / 1000) : sram)
            }
            out.float(L.unk9b4 + i * 4, cfg.sramK)     // `sram_k`
            out.u32(L.relMaxPowers + i * 4,
                    power.powerMilliwatts[i] * 100 / power.maxPowerMilliwatts)
            out.u32(L.relBoostFreqs + i * 4,
                    i > basePState && boostSpan > 0
                        ? (power.frequencyHz[i] - baseFrequency) / boostSpan : 0)
        }

        // The CS/AFR tables are for parts that have those blocks; t8103 does
        // not, and neither does the G14X revision override below them.
    }

    /// m1n1's `globals`: the firmware's own configuration, plus the space it
    /// and the driver use to talk to each other — which stays zero here,
    /// because it is the driver's to fill.
    ///
    /// Several fields have two names: m1n1's Rust calls one
    /// `progress_check_interval_3d` where the layout, generated from m1n1's
    /// Python model, calls it `unk_11020`. The offsets are the same. Where they
    /// disagree the Rust name is in a comment, since that is the one to grep
    /// for when reading m1n1.
    static func fillGlobals(_ out: GPUBuffer, power: GPUPowerConfig) {
        typealias L = GlobalsLayout
        let cfg = GPUChipConfig.self

        let periodMs = cfg.powerSamplePeriod
        let periodSeconds = SoftFloat(periodMs) / cfg.thousand
        let avgPowerFilterTCPeriods = cfg.avgPowerFilterTCms / periodMs
        let maxPStateScaled = 100 * power.maxPState

        // ktrace_enable, unk_24, debug, unk_30 and unk_2c_0 are all written as
        // zero. (m1n1 has `ktrace_enable: 0xffffffff` commented out beside it.)
        out.u32(L.unk240, 3000)                    // `V >= V13_2`
        out.u32(L.unk28, 1)
        out.u32(L.unk2c, 1)
        out.u32(L.unk34, 120)

        out.u16(L.unk54, cfg.globalUnk54)
        out.u16(L.unk56, 40)
        out.u16(L.unk58, 0xffff)
        out.u32(L.unk5e, 1)
        out.u32(L.unk66, 1)

        out.u32(L.unk8900, 1)
        out.u32(L.maxPower, power.maxPowerMilliwatts)
        out.u32(L.maxPstateScaled, maxPStateScaled)
        out.u32(L.maxPstateScaled2, maxPStateScaled)
        out.u32(L.maxPstateScaled3, maxPStateScaled)
        out.u32(L.powerZoneCount, cfg.powerZoneCount)
        out.u32(L.avgPowerFilterTcPeriods, avgPowerFilterTCPeriods)
        out.float(L.avgPowerKiDt, cfg.avgPowerKiOnly * periodSeconds)
        out.float(L.avgPowerKp, cfg.avgPowerKp)
        out.u32(L.avgPowerMinDutyCycle, cfg.avgPowerMinDutyCycle)
        out.u32(L.avgPowerTargetFilterTc, cfg.avgPowerTargetFilterTC)
        out.u32(L.unk89bc, cfg.unk8cc)
        out.u32(L.fastDie0ReleaseTemp, 100 * cfg.fastDie0ReleaseTemp)
        out.i32(L.unk89c4, cfg.unk87c)
        // fast_die0_prop_tgt_delta is 0 on this chip.
        out.float(L.fastDie0Kp, cfg.fastDie0ProportionalGain)
        out.float(L.fastDie0KiDt, cfg.fastDie0IntegralGain * periodSeconds)
        out.u32(L.unk89e0, 1)
        out.u32(L.maxPower2, power.maxPowerMilliwatts)
        out.float(L.ppmKp, cfg.ppmKp)
        out.float(L.ppmKiDt, cfg.ppmKi * periodSeconds)
        out.u32(L.unk89f48, 1)
        // idle_off_standby_timer, unk_hws2_4 and unk_hws2_24 are all zero here.
        out.u32(L.unk900c, 1)
        out.u32(L.unk90100, 1)
        out.u32(L.unk903c, 1)                      // 0 below V13_0B4
        out.u32(L.faultControl, 0xb)
        out.u32(L.doInit, 1)
        out.u32(L.unk11020, 40)                    // progress_check_interval_3d
        out.u32(L.unk11024, 10)                    // progress_check_interval_ta
        out.u32(L.unk11028, 250)                   // progress_check_interval_cl
        out.u32(L.unk1102c0, 1)
        out.u32(L.unk1102c4, 1)
        out.u32(L.unk1102c8, 100)
        out.u32(L.unk1102cC, 1)
        out.u32(L.idleToOffDelayMs, cfg.idleOffDelayMs)
        out.u32(L.fenderIdleToOffDelayMs, cfg.fenderIdleOffDelayMs)
        out.u32(L.fwEarlyWakeTimeoutMs, cfg.fwEarlyWakeTimeoutMs)
        out.u32(L.unk118e0, 40)                    // cl_context_switch_timeout_ms
        out.u32(L.unk118e40, 50)                   // cl_kill_timeout_ms

        hwShared1(out, table: L.hws1Table, unkA4: L.hws1UnkA4)
        hwShared2(out, table: L.hws2Table, unk28: L.hws2Unk28, unk508: L.hws2Unk508)
        // hw_shared3 has an empty table on this chip, and `global_tab` is None,
        // so neither writes anything.

        out.u32(L.powerZones0Target, cfg.powerZoneTarget)
        out.u32(L.powerZones0TargetOff, cfg.powerZoneTarget - cfg.powerZoneTargetOffset)
        out.u32(L.powerZones0Tc, cfg.powerZoneFilterTC)
    }

    /// m1n1's `hw_shared1`, which goes into both `hw-cal-a` and `globals`.
    private static func hwShared1(_ out: GPUBuffer, table: Int, unkA4: Int) {
        out.u32(unkA4, GPUChipConfig.shared1A4)
        for i in 0..<GPUChipConfig.shared1Count {
            out.i32(table + i * 4, GPUChipConfig.shared1Table(i))
        }
    }

    /// m1n1's `hw_shared2`, likewise. The curve half is `shared2_curves`, which
    /// is `None` on this chip, so m1n1 returns before reaching it.
    private static func hwShared2(_ out: GPUBuffer, table: Int, unk28: Int, unk508: Int) {
        out.fill(unk28, count: 16, with: 0xff)
        out.u32(unk508, GPUChipConfig.shared2Unk508)
        for i in 0..<GPUChipConfig.shared2Count {
            out.i32(table + i * 4, GPUChipConfig.shared2Table(i))
        }
    }
}
