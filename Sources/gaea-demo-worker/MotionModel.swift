import AVFoundation
import CoreGraphics
import Foundation
import GaeaPluginKit
import GaeaProtocol
import MLXToolKit

// `demo-motion`: a stand-in for MES `motion.capture` (a video of one person in, a VRM Animation out: MES Motion 0.1, RFC
// 0016; Gaea AB-A-0440), so a host's motion path and the conformance suite's MOTION tests can run without weights. It
// isn't a model. It follows a blue shirt: the hips go where the shirt goes, and the arms rise as its sleeves do.
//
// The request and the answer go through GaeaPluginKit's `MotionCaptures`, as a plugin on an MLXEngine package's do.

/// What the stand-in does, for its surface and for its offer (`MotionCaptures.supports` and `limits`). It takes a field of
/// view and reports it, and nothing it makes depends on it.
let motionControls = MotionCaptureControls(maxSeconds: 60, cameras: [.still], subject: true, fieldOfView: true, fingers: false,
                                           contacts: true, worldPath: true, cuts: false, deterministic: true)

/// One frame at a time, read at a stride: under 0.5 GB for 4K video.
let motionManifest = PackageManifest(
    license: LicenseDeclaration(weightLicense: .apache2, portCodeLicense: .apache2),
    provenance: Provenance(sourceRepo: "xocialize-code/gaea-plugin-demo", revision: "0.7.0", tier: 1),
    requirements: RequirementsManifest(
        footprints: [QuantFootprint(quant: .fp32, residentBytes: 0, peakActivationBytes: 500_000_000)],
        requiredBackends: [.metalGPU]),
    surfaces: [MotionCaptureContract.descriptor(
        name: "demo_motion", summary: "The way of a blue shirt as a clip: a smoke test for a host's motion path, not a model.", controls: motionControls)])

final class MotionModel: PluginModel, @unchecked Sendable {
    /// The clip's rate, whatever the video's.
    static let fps = 30.0

    func prepare(lane: LaneDefinition, context: WorkerContext) async throws {}
    func unload() async {}

    func run(_ job: Job, context: RunContext) async throws -> RunResult {
        guard job.operation == MotionCaptures.operation, let url = job.input("video") else {
            throw GPPError(.unsupportedOperation, "demo-motion only reads the motion of a video.")
        }
        let mapped = try MotionCaptures.request(job)
        // MLXEngine checks a package's requests against its declaration; a stand-in without an engine does it itself.
        if let refusal = motionControls.refusal(for: mapped.request) { throw GPPError(.invalidRequest, refusal) }
        let response = try await capture(url, mapped.request, context: context)
        return try MotionCaptures.result(response, for: mapped, controls: motionControls, outputDir: job.outputDir)
    }

    func capture(_ url: URL, _ request: MotionCaptureRequest, context: RunContext) async throws -> MotionCaptureResponse {
        let frames = try await Shirt.read(url, from: request.start ?? 0, to: request.end) { done, of in
            try context.checkCancellation()
            context.progress("track", step: done, of: of)
        }
        guard let last = frames.last else { throw GPPError(.invalidRequest, "The video has no frame in that span.", detail: ["mes_code": "input_invalid", "param": "video"]) }
        let start = request.start ?? 0, end = request.end ?? last.until, span = VideoSpan.seconds(start, end)
        let nobody = MotionCaptureResponse(motion: nil, span: span, camera: .still)

        // Whom to follow: the shirt at the point and moment asked for, or the largest there is.
        func frame(at seconds: Double) -> Int { frames.lastIndex { $0.at <= seconds + 1e-3 } ?? 0 }
        let first: Int, chosen: Shirt
        if let subject = request.subject {
            first = frame(at: subject.time ?? start)
            guard let hit = frames[first].shirts.first(where: { $0.holds(subject.x, subject.y) }) else { return nobody }
            chosen = hit
        } else {
            guard let seen = frames.firstIndex(where: { !$0.shirts.isEmpty }) else { return nobody }
            first = seen
            chosen = frames[seen].shirts.max { $0.pixels < $1.pixels }!
        }
        // From there on and back, the nearest shirt in each frame.
        var followed = [Shirt?](repeating: nil, count: frames.count)
        for way in [Array(first..<frames.count), Array((0...first).reversed())] {
            var at = chosen
            for i in way {
                followed[i] = frames[i].shirts.min { abs($0.middle - at.middle) < abs($1.middle - at.middle) }
                at = followed[i] ?? at
            }
        }

        // The clip's frames, the pose held where the shirt is out of sight, and those gaps.
        try context.checkCancellation()
        let n = max(2, Int(((end - start) * Self.fps).rounded()))
        var held = chosen, poses: [Shirt] = [], lost: [VideoSpan] = []
        for k in 0..<n {
            let t = start + Double(k) / Self.fps
            if let shirt = followed[frame(at: t)] { held = shirt } else {
                let until = min(end, t + 1 / Self.fps)
                if let gap = lost.last, abs(gap.end - t) < 1e-6 { lost[lost.count - 1] = .seconds(gap.start, until) } else { lost.append(.seconds(t, until)) }
            }
            poses.append(held)
        }
        context.progress("export", step: 1, of: 1)
        let clip = DemoClip(poses)
        let motion = Motion(data: try clip.vrma(fps: Self.fps, model: "Demo motion"), fps: Self.fps, frames: n, bones: DemoClip.bones.map(\.name))
        let still = poses.indices.map { k -> [Double] in
            let next = poses[min(k + 1, n - 1)]
            return [1, 1, abs(next.left - poses[k].left) < 0.01 ? 1 : 0, abs(next.right - poses[k].right) < 0.01 ? 1 : 0]
        }
        return MotionCaptureResponse(
            motion: motion, contacts: MotionContacts(fps: Self.fps, frames: n, bones: ["leftFoot", "rightFoot", "leftHand", "rightHand"], still: still),
            span: span, camera: .still, fieldOfViewDegrees: request.fieldOfViewDegrees ?? 53, fieldOfViewAssumed: request.fieldOfViewDegrees == nil,
            lost: lost, severalPeople: frames.contains { $0.shirts.count > 1 })
    }
}

/// A blue shirt in the upright picture, everything in shares of its width and height.
struct Shirt {
    var middle: Double, x0: Double, x1: Double, y0: Double, y1: Double, pixels: Int
    /// How far each arm is raised, in radians from hanging. The person faces the camera: their left is on the right.
    var left: Double, right: Double
    /// A metre as a share of the picture's width and of its height.
    var metre: (x: Double, y: Double)

    /// Whether a point is on the person: between the sleeves, from above the head to below the feet.
    func holds(_ x: Double, _ y: Double) -> Bool {
        x >= x0 && x <= x1 && y >= y0 - 0.36 * metre.y && y <= y1 + 0.94 * metre.y
    }

    /// The shirts in each frame from `start` to `end`, with when the frame is shown.
    static func read(_ url: URL, from start: Double, to end: Double?,
                     progress: (Int, Int) throws -> Void) async throws -> [(at: Double, until: Double, shirts: [Shirt])] {
        func refused(_ why: String) -> GPPError { GPPError(.invalidRequest, why, detail: ["mes_code": "input_invalid", "param": "video"]) }
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first else { throw refused("The video can't be read.") }
        // The composition turns a turned video upright.
        let composition = try await AVVideoComposition.videoComposition(withPropertiesOf: asset)
        let output = AVAssetReaderVideoCompositionOutput(videoTracks: [track],
                                                         videoSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        output.videoComposition = composition
        output.alwaysCopiesSampleData = false
        let reader = try AVAssetReader(asset: asset)
        reader.add(output)
        let length = try await asset.load(.duration).seconds, step = composition.frameDuration.seconds
        reader.timeRange = CMTimeRange(start: CMTime(seconds: max(0, start - step), preferredTimescale: 90_000),
                                       end: CMTime(seconds: min(length, end ?? length), preferredTimescale: 90_000))
        guard reader.startReading() else { throw refused("The video can't be read.") }
        defer { reader.cancelReading() }
        let expected = max(1, Int((reader.timeRange.duration.seconds / step).rounded()))
        var frames: [(at: Double, until: Double, shirts: [Shirt])] = []
        while let sample = output.copyNextSampleBuffer() {
            guard let buffer = CMSampleBufferGetImageBuffer(sample) else { continue }
            let at = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            frames.append((at, at + step, find(buffer)))
            try progress(min(frames.count, expected), expected)
        }
        if reader.status == .failed { throw refused("The video can't be read.") }
        return frames
    }

    /// The shirts of one picture, left to right: blue columns with nothing blue between one and the next.
    static func find(_ buffer: CVPixelBuffer) -> [Shirt] {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) else { return [] }
        let row = CVPixelBufferGetBytesPerRow(buffer), full = (w: CVPixelBufferGetWidth(buffer), h: CVPixelBufferGetHeight(buffer))
        // About 320 points on the longer side are enough.
        let stride = max(1, max(full.w, full.h) / 320), w = full.w / stride, h = full.h / stride
        var blue = [Bool](repeating: false, count: w * h), columns = [Int](repeating: 0, count: w)
        for y in 0..<h {
            for x in 0..<w {
                let p = base + y * stride * row + x * stride * 4
                if Int(p[0]) > Int(p[2]) + 32, Int(p[0]) > Int(p[1]) + 20 { blue[y * w + x] = true; columns[x] += 1 }
            }
        }
        var out: [Shirt] = [], x = 0
        while x < w {
            guard columns[x] > 1 else { x += 1; continue }
            let x0 = x
            while x < w, columns[x] > 1 { x += 1 }
            let x1 = x - 1, rows = (0..<h).filter { y in (x0...x1).contains { blue[y * w + $0] } }, pixels = columns[x0...x1].reduce(0, +)
            guard pixels > w * h / 400, let y0 = rows.first, let y1 = rows.last, y1 > y0 + 8 else { continue }
            // The shirt is 47 cm from collar to hem, and its lowest rows are the torso alone.
            let metre = Double(y1 - y0) / 0.47
            let low = ((y1 - (y1 - y0) / 8)...y1).flatMap { y in (x0...x1).filter { blue[y * w + $0] } }
            let middle = Double(low.reduce(0, +)) / Double(max(1, low.count))
            func raised(_ reach: Double) -> Double { asin(min(1, max(0, (reach / metre - 0.239) / 0.28))) }
            out.append(Shirt(middle: middle / Double(w), x0: Double(x0) / Double(w), x1: Double(x1 + 1) / Double(w), y0: Double(y0) / Double(h),
                             y1: Double(y1 + 1) / Double(h), pixels: pixels, left: raised(Double(x1) - middle), right: raised(middle - Double(x0)),
                             metre: (metre / Double(w), metre / Double(h))))
        }
        return out
    }
}

/// The clip by MES Motion §1: a VRM Animation 1.0 GLB, a T-pose at rest facing +Z with its feet on the floor, one rotation
/// track for each bone and the hips' way.
struct DemoClip {
    /// Each bone, the one it hangs from, and where from it in the T-pose, in metres (the left arm along +X).
    static let bones: [(name: String, parent: Int, offset: [Double])] = [
        ("hips", -1, [0, 0.95, 0]), ("spine", 0, [0, 0.12, 0]), ("chest", 1, [0, 0.15, 0]), ("neck", 2, [0, 0.22, 0]), ("head", 3, [0, 0.09, 0]),
        ("leftUpperArm", 2, [0.18, 0.15, 0]), ("leftLowerArm", 5, [0.28, 0, 0]), ("leftHand", 6, [0.25, 0, 0]),
        ("rightUpperArm", 2, [-0.18, 0.15, 0]), ("rightLowerArm", 8, [-0.28, 0, 0]), ("rightHand", 9, [-0.25, 0, 0]),
        ("leftUpperLeg", 0, [0.09, -0.05, 0]), ("leftLowerLeg", 11, [0, -0.41, 0]), ("leftFoot", 12, [0, -0.41, 0]),
        ("rightUpperLeg", 0, [-0.09, -0.05, 0]), ("rightLowerLeg", 14, [0, -0.41, 0]), ("rightFoot", 15, [0, -0.41, 0]),
    ]
    let shirts: [Shirt]
    init(_ shirts: [Shirt]) { self.shirts = shirts }

    /// A bone's turn in a pose, about Z: the arms come down from the T-pose to where the sleeves are.
    static func turn(_ bone: String, _ shirt: Shirt) -> [Double] {
        let angle = bone == "leftUpperArm" ? shirt.left - .pi / 2 : bone == "rightUpperArm" ? .pi / 2 - shirt.right : 0
        return [0, 0, sin(angle / 2), cos(angle / 2)]
    }

    func vrma(fps: Double, model: String) throws -> Data {
        var bin = Data(), views: [[String: Any]] = [], accessors: [[String: Any]] = []
        func floats(_ rows: [[Double]], _ type: String, bounds: Bool = false) -> Int {
            views.append(["buffer": 0, "byteOffset": bin.count, "byteLength": rows.count * rows[0].count * 4])
            for value in rows.joined() { withUnsafeBytes(of: Float(value).bitPattern.littleEndian) { bin.append(contentsOf: $0) } }
            var accessor: [String: Any] = ["bufferView": views.count - 1, "componentType": 5126, "count": rows.count, "type": type]
            if bounds { accessor["min"] = [Double(Float(rows.first![0]))]; accessor["max"] = [Double(Float(rows.last![0]))] }
            accessors.append(accessor)
            return accessors.count - 1
        }
        let time = floats(shirts.indices.map { [Double($0) / fps] }, "SCALAR", bounds: true)
        let way = floats(shirts.map { [($0.middle - shirts[0].middle) / $0.metre.x, Self.bones[0].offset[1], 0] }, "VEC3")
        var samplers: [[String: Any]] = [["input": time, "output": way, "interpolation": "LINEAR"]]
        var channels: [[String: Any]] = [["sampler": 0, "target": ["node": 0, "path": "translation"]]]
        for (i, bone) in Self.bones.enumerated() {
            channels.append(["sampler": samplers.count, "target": ["node": i, "path": "rotation"]])
            samplers.append(["input": time, "output": floats(shirts.map { Self.turn(bone.name, $0) }, "VEC4"), "interpolation": "LINEAR"])
        }
        let nodes = Self.bones.enumerated().map { i, bone -> [String: Any] in
            let children = Self.bones.indices.filter { Self.bones[$0].parent == i }
            return ["name": bone.name, "translation": bone.offset].merging(children.isEmpty ? [:] : ["children": children]) { $1 }
        }
        let json: [String: Any] = [
            "asset": ["version": "2.0", "generator": "gaea-plugin-demo", "extras": ["mes": ["ai_generated": true, "model": model] as [String: Any]]] as [String: Any],
            "scene": 0, "scenes": [["nodes": [0]]], "nodes": nodes, "buffers": [["byteLength": bin.count]], "bufferViews": views, "accessors": accessors,
            "animations": [["name": "Motion", "samplers": samplers, "channels": channels] as [String: Any]], "extensionsUsed": ["VRMC_vrm_animation"],
            "extensions": ["VRMC_vrm_animation": ["specVersion": "1.0", "humanoid": ["humanBones": Dictionary(uniqueKeysWithValues:
                Self.bones.enumerated().map { ($1.name, ["node": $0]) })]] as [String: Any]],
        ]
        var text = try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys, .withoutEscapingSlashes])
        while text.count % 4 != 0 { text.append(0x20) }
        var out = Data("glTF".utf8)
        func append(_ value: Int) { withUnsafeBytes(of: UInt32(value).littleEndian) { out.append(contentsOf: $0) } }
        append(2); append(12 + 8 + text.count + 8 + bin.count)
        append(text.count); append(0x4E4F_534A); out.append(text)
        append(bin.count); append(0x004E_4942); out.append(bin)
        return out
    }
}
