/*
 RAVEMedia - Stable Audio's speech separation over a stream's chunks.

 `EQStreamEngine`'s reader hands over whatever its source decodes, one
 packet at a time (1024 frames of AAC, 1536 of AC-3), or a second at a time
 from a file. The separator has to hear those as one stream: this stage
 converts them to 48 kHz once, with one converter that keeps its state,
 pushes them through one `SpeechSeparator` stream, and hands the output back
 cut where the input chunks were cut, each piece stamped with its own chunk's
 time, about a second later. A jump in the chunks' times (more than 100 ms)
 or a new format ends the stream and starts another.

 Lives on the reader's task; not thread-safe.
 */

import AVFoundation
import Foundation

nonisolated final class SpeechSeparationStage {
    let modelURL: URL
    private let separator: SpeechSeparator
    /// The stream's 48 kHz planar format; nil between streams.
    private var format: AVAudioFormat?
    private var sourceFormat: AVAudioFormat?
    private var converter: AVAudioConverter?
    private var bedDuckMaxDB: Float = 10
    /// Where the next chunk should start on the item's timeline.
    private var expectedTime = 0.0
    /// The input chunks not yet given back: each one's length at 48 kHz and its time.
    private var spans: [(frames: Int, time: Double)] = []
    /// How much of `spans.first` has been given back.
    private var spanOffset = 0

    private static let maxGap = 0.1

    /// Takes a warm separator from the pool (blocking while the model loads, the first time).
    init(modelURL: URL) throws {
        self.modelURL = modelURL
        separator = try SpeechSeparatorPool.shared.checkOut(modelURL)
    }

    deinit {
        SpeechSeparatorPool.shared.checkIn(separator, modelURL: modelURL)
    }

    /// Takes the reader's next chunk and returns the separated audio now finished.
    /// On a model error the stream's unprocessed audio comes back instead, so
    /// nothing goes missing, and the error is thrown on the next call.
    func process(_ chunk: EQStreamChunk, bedDuckMaxDB: Float) throws -> [EQStreamChunk] {
        let source = chunk.buffer.format
        var out: [EQStreamChunk] = []
        if format != nil {
            let continuous = sourceFormat == source && bedDuckMaxDB == self.bedDuckMaxDB
                && abs(chunk.time - expectedTime) <= Self.maxGap
            if !continuous { out += try finish() }
        }
        if format == nil {
            guard begin(source: source, bedDuckMaxDB: bedDuckMaxDB) else { return out + [chunk] }
        }
        expectedTime = chunk.time + Double(chunk.buffer.frameLength) / source.sampleRate
        let planar = convert(chunk.buffer)
        guard let first = planar.first, !first.isEmpty else { return out }
        spans.append((first.count, chunk.time))
        do {
            out += pieces(of: try separator.push(planar))
        } catch {
            out += abandon()
            throw StageError(partial: out, underlying: error)
        }
        return out
    }

    /// Ends the stream: everything still held, separated.
    func finish() throws -> [EQStreamChunk] {
        guard format != nil else { return [] }
        do {
            let rest = pieces(of: try separator.finish())
            end()
            return rest
        } catch {
            let rest = abandon()
            throw StageError(partial: rest, underlying: error)
        }
    }

    /// Thrown with the audio that was ready (unprocessed where the model failed).
    struct StageError: Error {
        let partial: [EQStreamChunk]
        let underlying: Error
    }

    // MARK: - Private

    private func begin(source: AVAudioFormat, bedDuckMaxDB: Float) -> Bool {
        let channels = source.channelCount
        guard channels > 0 else { return false }
        let target: AVAudioFormat?
        if let layout = source.channelLayout {
            target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: SpeechSeparator.sampleRate,
                                   interleaved: false, channelLayout: layout)
        } else {
            target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: SpeechSeparator.sampleRate,
                                   channels: channels, interleaved: false)
        }
        guard let target else { return false }
        if source == target {
            converter = nil
        } else {
            guard let made = AVAudioConverter(from: source, to: target) else { return false }
            converter = made
        }
        format = target
        sourceFormat = source
        self.bedDuckMaxDB = bedDuckMaxDB
        spans = []
        spanOffset = 0
        separator.begin(channelCount: Int(channels),
                        roles: SpeechSeparator.ChannelRoles(layout: source.channelLayout, channelCount: Int(channels)),
                        bedDuckMaxDB: bedDuckMaxDB)
        return true
    }

    private func end() {
        format = nil
        sourceFormat = nil
        converter = nil
        spans = []
        spanOffset = 0
    }

    /// The stream's unprocessed remainder, as chunks; ends the stream.
    private func abandon() -> [EQStreamChunk] {
        let rest = pieces(of: separator.drainUnprocessed(), processed: false)
        end()
        return rest
    }

    /// `buffer` as planar 48 kHz floats, through the stream's one converter.
    private func convert(_ buffer: AVAudioPCMBuffer) -> [[Float]] {
        guard let format else { return [] }
        let channels = Int(format.channelCount)
        guard let converter else {
            guard let data = buffer.floatChannelData else { return [] }
            let frames = Int(buffer.frameLength)
            return (0 ..< channels).map { Array(UnsafeBufferPointer(start: data[$0], count: frames)) }
        }
        let ratio = format.sampleRate / max(1, buffer.format.sampleRate)
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 64
        guard let converted = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return [] }
        var fed = false
        var error: NSError?
        // `.noDataNow`, not end of stream: the converter keeps its filter state for the next chunk.
        _ = converter.convert(to: converted, error: &error) { _, status in
            if fed {
                status.pointee = .noDataNow
                return nil
            }
            fed = true
            status.pointee = .haveData
            return buffer
        }
        guard error == nil, let data = converted.floatChannelData else { return [] }
        let frames = Int(converted.frameLength)
        return (0 ..< channels).map { Array(UnsafeBufferPointer(start: data[$0], count: frames)) }
    }

    /// Output cut along the input chunks' boundaries, each piece at its chunk's time.
    private func pieces(of planar: [[Float]], processed: Bool = true) -> [EQStreamChunk] {
        guard let format, let first = planar.first, !first.isEmpty else { return [] }
        var out: [EQStreamChunk] = []
        var taken = 0
        while taken < first.count, let span = spans.first {
            let n = min(span.frames - spanOffset, first.count - taken)
            if n > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n)),
               let data = buffer.floatChannelData {
                buffer.frameLength = AVAudioFrameCount(n)
                for c in 0 ..< planar.count {
                    planar[c].withUnsafeBufferPointer { data[c].update(from: $0.baseAddress! + taken, count: n) }
                }
                let time = span.time + Double(spanOffset) / format.sampleRate
                out.append(EQStreamChunk(buffer: buffer, time: time, mlProcessed: processed))
            }
            taken += n
            spanOffset += n
            if spanOffset >= span.frames {
                spans.removeFirst()
                spanOffset = 0
            }
        }
        return out
    }
}
