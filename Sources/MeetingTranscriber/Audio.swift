import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation
import Darwin

struct AudioInput: Identifiable {
    let id: String
    let name: String
    let device: AudioDeviceID

    static var defaultDevice: AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout.size(ofValue: device))
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device)
        return status == noErr && device != kAudioObjectUnknown ? device : nil
    }

    static func recordingInputs(from devices: [AudioInput], meetingID: String, microphoneID: String,
                                defaultDevice: AudioDeviceID?) throws -> [Track: AudioInput] {
        let microphone = devices.first { microphoneID.isEmpty ? $0.device == defaultDevice : $0.id == microphoneID }
        guard let microphone else {
            throw MeetingError.message("No microphone is available. Connect one and choose it in Setup.")
        }
        // A microphone-only recording contains everyone in one track, so Azure should diarize it.
        guard !meetingID.isEmpty else { return [.meeting: microphone] }
        guard let meeting = devices.first(where: { $0.id == meetingID }) else {
            throw MeetingError.message("The meeting feed is disconnected. Reconnect it or set Meeting Feed to None in Setup.")
        }
        guard meeting.id != microphone.id else {
            throw MeetingError.message("Choose different devices for the meeting feed and microphone, or set Meeting Feed to None.")
        }
        return [.meeting: meeting, .microphone: microphone]
    }

    static func available() -> [AudioInput] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let system = AudioObjectID(kAudioObjectSystemObject)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var devices = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.stride)
        let status = devices.withUnsafeMutableBytes {
            AudioObjectGetPropertyData(system, &address, 0, nil, &size, $0.baseAddress!)
        }
        guard status == noErr else { return [] }
        return devices.prefix(Int(size) / MemoryLayout<AudioDeviceID>.stride).compactMap { device in
            var input = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreams,
                mScope: kAudioDevicePropertyScopeInput,
                mElement: kAudioObjectPropertyElementMain
            )
            var inputSize: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(device, &input, 0, nil, &inputSize) == noErr,
                  inputSize > 0,
                  let id = stringProperty(kAudioDevicePropertyDeviceUID, device),
                  let name = stringProperty(kAudioObjectPropertyName, device)
            else { return nil }
            return AudioInput(id: id, name: name, device: device)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private static func stringProperty(_ selector: AudioObjectPropertySelector, _ device: AudioDeviceID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain
        )
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout.size(ofValue: value))
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }
}

final class AudioRecorder {
    private let engine = AVAudioEngine()
    private let lock = NSLock()
    private var file: AVAudioFile?
    private var installed = false
    private var firstSample: UInt64?
    private var lastSample: UInt64?
    private var writeError: Error?

    var healthy: Bool {
        guard engine.isRunning else { return false }
        return lock.withLock {
            guard writeError == nil else { return false }
            guard let lastSample else { return false }
            let now = mach_absolute_time()
            return now <= lastSample || AVAudioTime.seconds(forHostTime: now - lastSample) < 3
        }
    }

    func start(device: AudioInput, url: URL, live: AsyncThrowingStream<Data, Error>.Continuation? = nil) throws {
        let input = engine.inputNode
        var id = device.device
        guard let unit = input.audioUnit,
              AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                   &id, UInt32(MemoryLayout<AudioDeviceID>.size)) == noErr else {
            throw MeetingError.message("Couldn’t open \(device.name). Reconnect it and refresh audio inputs.")
        }
        let format = input.outputFormat(forBus: 0)
        guard format.channelCount > 0, format.sampleRate > 0 else {
            throw MeetingError.message("\(device.name) has no available input channels.")
        }
        var settings = format.settings
        settings.removeValue(forKey: AVLinearPCMIsNonInterleaved)
        file = try AVAudioFile(forWriting: url, settings: settings,
                               commonFormat: format.commonFormat, interleaved: format.isInterleaved)
        let captionAudio = live.flatMap { LiveCaptionAudio(input: format, stream: $0) }
        if captionAudio == nil {
            live?.finish(throwing: MeetingError.message("This input couldn’t be converted for live captions."))
        }
        input.installTap(onBus: 0, bufferSize: 2_048, format: format) { [weak self] buffer, time in
            self?.append(buffer, time: time)
            captionAudio?.append(buffer)
        }
        installed = true
        try engine.start()
    }

    private func append(_ buffer: AVAudioPCMBuffer, time: AVAudioTime) {
        lock.withLock {
            guard let file, writeError == nil, buffer.frameLength > 0 else { return }
            let hostTime = time.isHostTimeValid ? time.hostTime : mach_absolute_time()
            if firstSample == nil { firstSample = hostTime }
            lastSample = hostTime
            do { try file.write(from: buffer) } catch { writeError = error }
        }
    }

    @discardableResult
    func stop() -> UInt64? {
        engine.stop()
        if installed {
            engine.inputNode.removeTap(onBus: 0)
            installed = false
        }
        return lock.withLock {
            file = nil
            return firstSample
        }
    }
}

// Owned by one input tap; conversion never waits on the network.
final class LiveCaptionAudio {
    private let converter: AVAudioConverter
    private let stream: AsyncThrowingStream<Data, Error>.Continuation
    private var active = true

    init?(input: AVAudioFormat, stream: AsyncThrowingStream<Data, Error>.Continuation) {
        guard let output = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: AudioFile.speechSampleRate,
                                         channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: input, to: output) else { return nil }
        converter.downmix = true
        self.converter = converter
        self.stream = stream
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        guard active, buffer.frameLength > 0 else { return }
        let format = converter.outputFormat
        let frames = ceil(Double(buffer.frameLength) * format.sampleRate / buffer.format.sampleRate)
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames) + 256) else {
            fail()
            return
        }
        var provided = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            inputStatus.pointee = provided ? .noDataNow : .haveData
            guard !provided else { return nil }
            provided = true
            return buffer
        }
        guard status != .error, let samples = output.int16ChannelData?[0] else {
            fail()
            return
        }
        guard output.frameLength > 0 else { return }
        let bytes = Data(bytes: samples, count: Int(output.frameLength) * MemoryLayout<Int16>.size)
        switch stream.yield(bytes) {
        case .enqueued: break
        case .dropped: fail("The live caption connection fell behind. Recording continues.")
        case .terminated: active = false
        @unknown default: fail()
        }
    }

    private func fail(_ message: String = "This input couldn’t be converted for live captions.") {
        active = false
        stream.finish(throwing: MeetingError.message(message))
    }
}

enum AudioFile {
    static let maxSeconds = 7_190.0
    static let minVoiceClipMilliseconds = 3_000
    static let maxVoiceClipMilliseconds = 8_000
    static let speechSampleRate = 16_000.0

    static func readVoiceSamples(from input: AVAudioFile, phrase: Phrase) throws -> [Float]? {
        let format = input.processingFormat
        guard format.sampleRate == speechSampleRate, format.channelCount == 1, format.commonFormat == .pcmFormatFloat32 else {
            throw MeetingError.message("Speaker matching needs the mono audio prepared for transcription.")
        }
        let framesPerMillisecond = format.sampleRate / 1_000
        let start = Double(max(0, phrase.offsetMilliseconds)) * framesPerMillisecond
        guard start < Double(input.length) else { return nil }
        let first = AVAudioFramePosition(start)
        let duration = min(maxVoiceClipMilliseconds, phrase.durationMilliseconds)
        guard duration >= minVoiceClipMilliseconds else { return nil }
        let count = min(input.length - first, AVAudioFramePosition(Double(duration) * framesPerMillisecond))
        guard Double(count) >= Double(minVoiceClipMilliseconds) * framesPerMillisecond else { return nil }
        input.framePosition = first
        var samples: [Float] = []
        samples.reserveCapacity(Int(count))
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8_192) else {
            throw MeetingError.message("Couldn’t prepare the voice clip.")
        }
        while samples.count < count {
            let remaining = AVAudioFrameCount(count - AVAudioFramePosition(samples.count))
            try input.read(into: buffer, frameCount: min(remaining, buffer.frameCapacity))
            guard buffer.frameLength > 0, let data = buffer.floatChannelData?[0] else {
                throw MeetingError.message("The recording ended before the voice clip was complete.")
            }
            samples.append(contentsOf: UnsafeBufferPointer(start: data, count: Int(buffer.frameLength)))
        }
        return samples
    }

    static func makeUpload(from inputURL: URL, to outputURL: URL) throws {
        let reader = try AVAudioFile(forReading: inputURL)
        let input = reader.processingFormat
        let length = Double(reader.length) / input.sampleRate
        guard length > 0 else { throw MeetingError.message("This audio file is empty.") }
        guard length <= maxSeconds else {
            throw MeetingError.message("Use a recording under two hours for Azure Speech.")
        }
        guard let output = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: speechSampleRate,
                                         channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: input, to: output),
              let source = AVAudioPCMBuffer(pcmFormat: input, frameCapacity: 8_192),
              let converted = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: 8_192)
        else { throw MeetingError.message("Couldn’t convert the recording to a WAV file.") }
        converter.downmix = true
        let temporary = outputURL.deletingPathExtension().appendingPathExtension("partial.wav")
        try? FileManager.default.removeItem(at: temporary)
        do {
            let writer: AVAudioFile
            do {
                writer = try AVAudioFile(forWriting: temporary, settings: output.settings,
                                         commonFormat: .pcmFormatInt16, interleaved: true)
            } catch {
                throw MeetingError.message("Couldn’t create the WAV upload: \(error.localizedDescription)")
            }
            var readError: Error?
            var conversionError: NSError?
            var status: AVAudioConverterOutputStatus
            repeat {
                converted.frameLength = 0
                status = converter.convert(to: converted, error: &conversionError) { frames, inputStatus in
                    let remaining = reader.length - reader.framePosition
                    guard remaining > 0 else {
                        inputStatus.pointee = .endOfStream
                        return nil
                    }
                    do {
                        let requested = min(remaining, Int64(min(frames, source.frameCapacity)))
                        try reader.read(into: source, frameCount: AVAudioFrameCount(requested))
                        inputStatus.pointee = source.frameLength == 0 ? .endOfStream : .haveData
                        return source.frameLength == 0 ? nil : source
                    } catch {
                        readError = MeetingError.message("Couldn’t read the original audio: \(error.localizedDescription)")
                        inputStatus.pointee = .endOfStream
                        return nil
                    }
                }
                if converted.frameLength > 0 {
                    do { try writer.write(from: converted) } catch {
                        throw MeetingError.message("Couldn’t write converted samples: \(error.localizedDescription)")
                    }
                }
            } while status == .haveData || status == .inputRanDry
            if let readError { throw readError }
            if status == .error {
                if let conversionError { throw conversionError }
                throw MeetingError.message("Couldn’t convert the recording.")
            }
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
        try FileManager.default.moveItem(at: temporary, to: outputURL)
    }
}
