// Zsound iOS: Real-time 32-bit float MTAudioProcessingTap powering 6-band EQ, ZS Quality Enhancement, LUFS normalization & true-peak limiter.
import AVFoundation
import MediaToolbox
import os

struct AudioDSPConfig: Sendable {
    var eqEnabled: Bool = false
    var bandsDb: [Double] = [0, 0, 0, 0, 0, 0]
    var bassBoostDb: Double = 0
    var monoAudio: Bool = false
    var zsHiFiEnhancer: Bool = true
    var zsProfile: ZSQualityProfile = .signature
    var normalizeVolume: Bool = false
    var version: UInt64 = 0
}

private final class TapContext {
    let dsp: LiveAudioDSP
    /// Player item this tap belongs to, for the trailing-silence report.
    let itemKey: ObjectIdentifier
    /// Consecutive frames below -55 dBFS RMS, so the engine can skip a silent tail.
    var silentFrames = 0
    /// LUFS boost of this deck's track. Attenuation is applied by AVPlayer.volume, so it never counts twice.
    let boost: Float
    var sampleRate: Double = 44100
    var cachedVersion: UInt64 = .max
    var coeffs: [BiquadCoeffs] = Array(repeating: .identity, count: 6)
    var preamp: Float = 1.0
    var stateL = BiquadChannelState()
    var stateR = BiquadChannelState()
    /// 12 ms fade-in after a seek or a resume, so it never clicks. The start of a track is left untouched (gapless).
    var fadeLength = 1
    var fadeLeft = 0

    init(dsp: LiveAudioDSP, itemKey: ObjectIdentifier, boost: Float) {
        self.dsp = dsp
        self.itemKey = itemKey
        self.boost = boost
    }
}

private func zsTapInit(
    tap: MTAudioProcessingTap,
    clientInfo: UnsafeMutableRawPointer?,
    tapStorageOut: UnsafeMutablePointer<UnsafeMutableRawPointer?>
) {
    if let clientInfo {
        _ = Unmanaged<TapContext>.fromOpaque(clientInfo).retain()
    }
    tapStorageOut.pointee = clientInfo
}

private func zsTapFinalize(tap: MTAudioProcessingTap) {
    let ptr = MTAudioProcessingTapGetStorage(tap)
    let ctx = Unmanaged<TapContext>.fromOpaque(ptr).takeUnretainedValue()
    ctx.dsp.forgetSilence(ctx.itemKey)
    Unmanaged<TapContext>.fromOpaque(ptr).release()
}

private func zsTapPrepare(
    tap: MTAudioProcessingTap,
    maxFrames: CMItemCount,
    processingFormat: UnsafePointer<AudioStreamBasicDescription>
) {
    let ctx = Unmanaged<TapContext>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
    let sr = processingFormat.pointee.mSampleRate
    ctx.sampleRate = sr > 0 ? sr : 44100
    ctx.stateL.reset()
    ctx.stateR.reset()
    ctx.stateL.configureLimiter(sampleRate: ctx.sampleRate)
    ctx.stateR.configureLimiter(sampleRate: ctx.sampleRate)
    ctx.fadeLength = max(1, Int(ctx.sampleRate * 0.012))
    ctx.fadeLeft = 0
    ctx.cachedVersion = .max
}

private func zsTapUnprepare(tap: MTAudioProcessingTap) {}

private func zsTapProcess(
    tap: MTAudioProcessingTap,
    numberFrames: CMItemCount,
    flags: MTAudioProcessingTapFlags,
    bufferListInOut: UnsafeMutablePointer<AudioBufferList>,
    numberFramesOut: UnsafeMutablePointer<CMItemCount>,
    flagsOut: UnsafeMutablePointer<MTAudioProcessingTapFlags>
) {
    var sourceRange = CMTimeRange.invalid
    let status = MTAudioProcessingTapGetSourceAudio(tap, numberFrames, bufferListInOut, flagsOut, &sourceRange, numberFramesOut)
    guard status == noErr, numberFramesOut.pointee > 0 else { return }

    let ctx = Unmanaged<TapContext>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
    let frames = Int(numberFramesOut.pointee)
    let buffers = UnsafeMutableAudioBufferListPointer(bufferListInOut)

    // Trailing-silence detector (runs on every path, bit-perfect included): a buffer above -55 dBFS RMS resets it.
    if flagsOut.pointee & MTAudioProcessingTapFlags(kMTAudioProcessingTapFlag_StartOfStream) != 0 {
        ctx.silentFrames = 0
    }
    var energy: Float = 0
    var sampleCount = 0
    for buffer in buffers {
        guard let raw = buffer.mData else { continue }
        let samples = raw.assumingMemoryBound(to: Float.self)
        let n = min(frames * Int(buffer.mNumberChannels), Int(buffer.mDataByteSize) / MemoryLayout<Float>.size)
        for i in 0..<n { energy += samples[i] * samples[i] }
        sampleCount += n
    }
    let silent = energy <= Float(sampleCount) * 3.16e-6 // (-55 dBFS)²
    ctx.silentFrames = silent ? ctx.silentFrames + frames : 0
    ctx.dsp.reportSilence(ctx.itemKey, seconds: Double(ctx.silentFrames) / ctx.sampleRate)

    let cfg = ctx.dsp.snapshot()
    let boost = cfg.normalizeVolume ? ctx.boost : 1.0
    let activeDSP = cfg.eqEnabled || cfg.zsHiFiEnhancer || boost > 1.001
    // Nothing active: the signal passes through untouched (no fade either, bit-perfect path).
    if !activeDSP && !cfg.monoAudio {
        return
    }

    // Start or resumption of the stream (seek, play after pause): clear filter memory and fade in again.
    if flagsOut.pointee & MTAudioProcessingTapFlags(kMTAudioProcessingTapFlag_StartOfStream) != 0 {
        ctx.stateL.reset()
        ctx.stateR.reset()
        ctx.fadeLeft = sourceRange.start.seconds < 0.05 ? 0 : ctx.fadeLength
    }

    if cfg.version != ctx.cachedVersion {
        let baseBands = cfg.eqEnabled ? cfg.bandsDb : [0, 0, 0, 0, 0, 0]
        let bass = cfg.eqEnabled ? cfg.bassBoostDb : 0.0
        let zsGains = cfg.zsHiFiEnhancer ? cfg.zsProfile.gainsDb : [0, 0, 0, 0]
        ctx.coeffs = ZSEqualizerDSP.computeAll(bandsDb: baseBands, bassBoostDb: bass, sampleRate: ctx.sampleRate)
            + ZSEqualizerDSP.zsCurve(gainsDb: zsGains, sampleRate: ctx.sampleRate)
        ctx.preamp = ZSEqualizerDSP.preampGain(bandsDb: baseBands + zsGains, bassBoostDb: bass) * boost
        ctx.cachedVersion = cfg.version
    }

    if buffers.count >= 2,
       let rawL = buffers[0].mData,
       let rawR = buffers[1].mData {
        let pL = rawL.assumingMemoryBound(to: Float.self)
        let pR = rawR.assumingMemoryBound(to: Float.self)
        ZSEqualizerDSP.processStereo(
            left: pL,
            right: pR,
            frameCount: frames,
            coeffs: ctx.coeffs,
            preamp: ctx.preamp,
            eqEnabled: activeDSP,
            mono: cfg.monoAudio,
            stateL: &ctx.stateL,
            stateR: &ctx.stateR
        )
    } else if buffers.count == 1, let raw = buffers[0].mData {
        let channels = Int(buffers[0].mNumberChannels)
        let ptr = raw.assumingMemoryBound(to: Float.self)
        if channels == 1 {
            ZSEqualizerDSP.processStereo(
                left: ptr,
                right: nil,
                frameCount: frames,
                coeffs: ctx.coeffs,
                preamp: ctx.preamp,
                eqEnabled: activeDSP,
                mono: false,
                stateL: &ctx.stateL,
                stateR: &ctx.stateR
            )
        } else if channels == 2 {
            for i in 0..<frames {
                let idx = i * 2
                var l = ptr[idx]
                var r = ptr[idx + 1]
                if cfg.monoAudio {
                    let m = 0.5 * (l + r)
                    l = m
                    r = m
                }
                if activeDSP {
                    l = ctx.stateL.process(l * ctx.preamp, coeffs: ctx.coeffs, applyLimiter: true)
                    r = ctx.stateR.process(r * ctx.preamp, coeffs: ctx.coeffs, applyLimiter: true)
                }
                ptr[idx] = l
                ptr[idx + 1] = r
            }
        }
    }

    if activeDSP && ctx.fadeLeft > 0 {
        let start = ctx.fadeLength - ctx.fadeLeft
        let n = min(frames, ctx.fadeLeft)
        for buffer in buffers {
            guard let raw = buffer.mData else { continue }
            let p = raw.assumingMemoryBound(to: Float.self)
            let channels = max(1, Int(buffer.mNumberChannels))
            for i in 0..<n {
                let gain = Float(start + i + 1) / Float(ctx.fadeLength)
                for c in 0..<channels { p[i * channels + c] *= gain }
            }
        }
        ctx.fadeLeft -= n
    }
}

final class LiveAudioDSP: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: AudioDSPConfig())
    private let silence = OSAllocatedUnfairLock(initialState: [ObjectIdentifier: Double]())

    func reportSilence(_ key: ObjectIdentifier, seconds: Double) {
        silence.withLock { $0[key] = seconds }
    }

    func forgetSilence(_ key: ObjectIdentifier) {
        silence.withLock { _ = $0.removeValue(forKey: key) }
    }

    /// Seconds of continuous silence (below -55 dBFS RMS) the tap of [item] has just played; 0 without a tap.
    func trailingSilence(for item: AVPlayerItem) -> Double {
        silence.withLock { $0[ObjectIdentifier(item)] ?? 0 }
    }

    func update(eqEnabled: Bool, bandsDb: [Double], bassBoostDb: Double, monoAudio: Bool) {
        lock.withLock { cfg in
            cfg.eqEnabled = eqEnabled
            cfg.bandsDb = bandsDb
            cfg.bassBoostDb = bassBoostDb
            cfg.monoAudio = monoAudio
            cfg.version &+= 1
        }
    }

    func updateHiFiEnhancer(_ enabled: Bool) {
        lock.withLock { cfg in
            guard cfg.zsHiFiEnhancer != enabled else { return }
            cfg.zsHiFiEnhancer = enabled
            cfg.version &+= 1
        }
    }

    func updateZSProfile(_ profile: ZSQualityProfile) {
        lock.withLock { cfg in
            guard cfg.zsProfile != profile else { return }
            cfg.zsProfile = profile
            cfg.version &+= 1
        }
    }

    func updateZSQualityEnhancement(_ enabled: Bool) {
        updateHiFiEnhancer(enabled)
    }

    func updateNormalization(_ enabled: Bool) {
        lock.withLock { cfg in
            guard cfg.normalizeVolume != enabled else { return }
            cfg.normalizeVolume = enabled
            cfg.version &+= 1
        }
    }

    func snapshot() -> AudioDSPConfig {
        lock.withLock { $0 }
    }

    @MainActor
    func attach(to item: AVPlayerItem, asset: AVURLAsset, loudnessDb: Double?) async {
        guard let track = (try? await asset.loadTracks(withMediaType: .audio))?.first else { return }
        let context = TapContext(dsp: self, itemKey: ObjectIdentifier(item), boost: max(1.0, ZSEqualizerDSP.lufsNormalizationGain(loudnessDb: loudnessDb)))
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: Unmanaged.passUnretained(context).toOpaque(),
            init: zsTapInit,
            finalize: zsTapFinalize,
            prepare: zsTapPrepare,
            unprepare: zsTapUnprepare,
            process: zsTapProcess
        )
        var tapOut: MTAudioProcessingTap?
        let status = MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks, kMTAudioProcessingTapCreationFlag_PreEffects, &tapOut)
        _ = context
        guard status == noErr, let tap = tapOut else {
            return
        }
        let params = AVMutableAudioMixInputParameters(track: track)
        params.audioTapProcessor = tap
        let mix = AVMutableAudioMix()
        mix.inputParameters = [params]
        item.audioMix = mix
    }
}
