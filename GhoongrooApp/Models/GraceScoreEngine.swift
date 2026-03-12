import Foundation
import CoreGraphics
import Vision

// MARK: - Score Result

struct ScoreResult {
    let graceScore: Double
    let postureAccuracy: Double
    let stepAccuracy: Double
    let timingPrecision: Double
    
    // New breakdown metrics
    let strongestRegion: String
    let weakestRegion: String
    let timelineDots: [Bool]
    
    // Legacy metrics to maintain module compatibility until PracticeReviewView is rewritten
    let jointAlignment: Double
    let balanceStability: Double
    let rhythmSync: Double
    let movementSmoothness: Double
    
    let detectedStep: String
    let stabilityLabel: String
    let mlPostureLabel: String
    let isInsufficientData: Bool
    let videoURL: URL?
    
    var rhythmAccuracy: Double { timingPrecision }
    var postureStability: Double { postureAccuracy }
    var handAlignment: Double { jointAlignment }
    var overallScore: Double { graceScore }
    var tips: [String] { [] }
    var samAccuracy: Double { timingPrecision }
    var driftCycles: [String] { [] }
    var cyclesCompleted: Int { 1 }
    var insights: [PracticeInsight] { [] }
    var annotations: [VideoAnnotation] { [] }
}

// MARK: - Grace Score Engine

/// A rigorous mathematical scoring engine for Kathak practice validation.
/// Implements Cosine Similarity, Bone Vector Normalization, and Beat Synchronization.
class GraceScoreEngine {
    
    // Internal state
    private var beatTimestamps: [TimeInterval]
    private let beatInterval: Double
    private var frameHistory: [KathakFrameData] = []
    
    // Weights
    private let wSpine: Double = 0.25
    private let wShoulders: Double = 0.20
    private let wArms: Double = 0.20
    private let wHips: Double = 0.15
    private let wKnees: Double = 0.10
    private let wTiming: Double = 0.10 // Appears in Posture Calculation per prompt
    
    // Memory mapping
    private var beatToFrameMap: [TimeInterval: KathakFrameData] = [:]
    
    init(beatTimestamps: [TimeInterval], beatInterval: Double) {
        self.beatTimestamps = beatTimestamps
        self.beatInterval = beatInterval
    }
    
    // MARK: - Processing
    
    func processFrame(_ frame: KathakFrameData) {
        frameHistory.append(frame)
    }
    
    // MARK: - Compute Final Score
    
    func computeFinalScore(videoURL: URL? = nil) -> ScoreResult {
        let insufficient = frameHistory.count < 10
        if insufficient {
            return generateFallbackScore(url: videoURL)
        }
        
        // 1. Map Frames to Beats (Timing Sync)
        mapBeatFrames()
        
        // 2. Calculate Timing Precision
        let timingPrecision = calculateTimingPrecision()
        
        // 3. Posture Matching Calculation (Over all Beats)
        var totalPostureScore: Double = 0.0
        var totalStepAccuracy: Double = 0.0
        
        // Region Trackers for Weak/Strong evaluation
        var regionScores: [String: [Double]] = [
            "Spine": [], "Shoulders": [], "Arms": [], "Hips": [], "Knees": []
        ]
        
        if beatToFrameMap.isEmpty {
           return generateFallbackScore(url: videoURL)
        }
        
        var timelineDots: [Bool] = []
        let sortedBeats = beatToFrameMap.keys.sorted()
        
        for beatTime in sortedBeats {
            let frame = beatToFrameMap[beatTime]!
            let eval = GraceScoreEngine.evaluatePoseAgainstReference(frame: frame)
            
            // Weighted deviation penalty (100 - error)
            let spineScore = max(0, 100 - eval.spineError)
            let shouldersScore = max(0, 100 - eval.shoulderError)
            let armsScore = max(0, 100 - eval.armError)
            let hipsScore = max(0, 100 - eval.hipError)
            let kneesScore = max(0, 100 - eval.kneeError)
            
            regionScores["Spine"]?.append(spineScore)
            regionScores["Shoulders"]?.append(shouldersScore)
            regionScores["Arms"]?.append(armsScore)
            regionScores["Hips"]?.append(hipsScore)
            regionScores["Knees"]?.append(kneesScore)
            
            // Combined posture score per beat
            let beatPosture = (spineScore * wSpine) +
                              (shouldersScore * wShoulders) +
                              (armsScore * wArms) +
                              (hipsScore * wHips) +
                              (kneesScore * wKnees) +
                              (timingPrecision * wTiming)
            
            totalPostureScore += beatPosture
            
            // If the structure holds better than 70%, it's a green dot.
            timelineDots.append(beatPosture > 70)
            
            // Step Accuracy: cosine similarity tracking (how close the shape matches)
            let shapeSim = eval.overallCosineSimilarity * 100.0
            totalStepAccuracy += shapeSim
        }
        
        let validBeatCount = Double(beatToFrameMap.count)
        let averagePostureScore = totalPostureScore / validBeatCount
        let stepAccuracy = clamp(totalStepAccuracy / validBeatCount, min: 0, max: 100)
        
        // 4. Final Grace Score Formula
        // Grace Score = (Average Posture Score × 0.6) + (Step Accuracy × 0.25) + (Timing Precision × 0.15)
        let graceScore = clamp(
            (averagePostureScore * 0.6) +
            (stepAccuracy * 0.25) +
            (timingPrecision * 0.15),
            min: 0, max: 100
        )
        
        // Find Strongest and Weakest Regions
        let avgRegions = regionScores.mapValues { vals in
            vals.isEmpty ? 50.0 : vals.reduce(0, +) / Double(vals.count)
        }
        let sortedRegions = avgRegions.sorted { $0.value < $1.value }
        let weakest = sortedRegions.first?.key ?? "Arms"
        let strongest = sortedRegions.last?.key ?? "Spine"
        
        let label = graceScore > 80 ? "Fluid & Graceful" : (graceScore > 65 ? "Good Structure" : "Keep Practicing")
        
        return ScoreResult(
            graceScore: graceScore,
            postureAccuracy: clamp(averagePostureScore, min: 0, max: 100),
            stepAccuracy: stepAccuracy,
            timingPrecision: timingPrecision,
            strongestRegion: strongest,
            weakestRegion: weakest,
            timelineDots: timelineDots,
            // Legacy Mappings
            jointAlignment: stepAccuracy,
            balanceStability: averagePostureScore,
            rhythmSync: timingPrecision,
            movementSmoothness: stepAccuracy,
            detectedStep: "Aramandi Drill", // Statically assigned context for now
            stabilityLabel: graceScore > 75 ? "Solid" : "Needs Work",
            mlPostureLabel: label,
            isInsufficientData: false,
            videoURL: videoURL
        )
    }
    
    // MARK: - Timing & Mapping
    
    private func mapBeatFrames() {
        beatToFrameMap.removeAll()
        for beatTime in beatTimestamps {
            // Find closest frame to this exact audio beat timestamp
            if let closest = frameHistory.min(by: { abs($0.timestamp - beatTime) < abs($1.timestamp - beatTime) }) {
                // Ensure the frame occurred within a reasonable threshold (0.2s)
                if abs(closest.timestamp - beatTime) < 0.2 {
                    beatToFrameMap[beatTime] = closest
                }
            }
        }
    }
    
    private func calculateTimingPrecision() -> Double {
        var totalDeviation: Double = 0
        var count: Int = 0
        
        for beatTime in beatTimestamps {
            if let closestFrame = beatToFrameMap[beatTime] {
                // Determine millisecond deviation (max acceptable error is 0.3s)
                let diff = abs(closestFrame.timestamp - beatTime)
                // Normalize to a 0-100 score where 0 deviation = 100
                let precision = max(0, 100.0 - (diff / 0.3 * 100.0))
                totalDeviation += precision
                count += 1
            }
        }
        
        guard count > 0 else { return 50.0 }
        return totalDeviation / Double(count)
    }
    
    // MARK: - Posture & Vector Math
    
    // Represents the error metrics collected from a single frame compared to the Kathak ideal
    struct PostureEvaluation {
        let spineError: Double
        let shoulderError: Double
        let armError: Double
        let hipError: Double
        let kneeError: Double
        let overallCosineSimilarity: Double
    }
    
    static func evaluatePoseAgainstReference(frame: KathakFrameData) -> PostureEvaluation {
        // Step 1: Normalize coordinates
        // Calculate Torso Length for scale independence
        let neckPoint = frame.neck ?? CGPoint(x: 0, y: 0)
        let rootPoint = frame.root ?? CGPoint(x: 0, y: 0)
        let torsoLength = distance(neckPoint, rootPoint)
        let scale = torsoLength > 0 ? 1.0 / torsoLength : 1.0
        
        // Define stored generic Kathak reference vectors (Normalized)
        // Kathak requires straight vertical spine (0 dx)
        let refSpine = CGPoint(x: 0.0, y: -1.0)
        // Shoulders should be perfectly horizontal
        let refShoulders = CGPoint(x: 1.0, y: 0.0)
        // Arms organically swept out horizontally
        let refArmL = CGPoint(x: -1.0, y: 0.1)
        let refArmR = CGPoint(x: 1.0, y: 0.1)
        // Knees bent outward (Aramandi 120 deg)
        let refKneeL = CGPoint(x: -0.5, y: -0.5)
        let refKneeR = CGPoint(x: 0.5, y: -0.5)
        
        // Step 2: Extract User Real Vectors
        let userSpine = vector(from: rootPoint, to: neckPoint)
        
        let userShoulderLine = vector(from: frame.leftShoulder, to: frame.rightShoulder)
        
        let userArmL = vector(from: frame.leftShoulder, to: frame.leftElbow)
        let userArmR = vector(from: frame.rightShoulder, to: frame.rightElbow)
        
        let userKneeL = vector(from: frame.leftHip, to: frame.leftKnee)
        let userKneeR = vector(from: frame.rightHip, to: frame.rightKnee)
        
        // Step 3: Compute Vector Alignment Errors (Cosine Similarity)
        
        let spineError = (1.0 - cosineSimilarity(userSpine, refSpine)) * 50.0 // 0 to 100 penalty
        let shoulderError = (1.0 - abs(cosineSimilarity(userShoulderLine, refShoulders))) * 60.0 // Allow horizontal invert
        
        let armError = ((1.0 - cosineSimilarity(userArmL, refArmL)) + (1.0 - cosineSimilarity(userArmR, refArmR))) * 25.0
        let kneeError = ((1.0 - cosineSimilarity(userKneeL, refKneeL)) + (1.0 - cosineSimilarity(userKneeR, refKneeR))) * 25.0
        
        // Hip Symmetry error (height deviation)
        let hipError = abs((frame.leftHip?.y ?? 0) - (frame.rightHip?.y ?? 0)) * scale * 200.0
        
        // Overall Shape similarity for Step Accuracy
        // Bounding the cosine averages
        let shapeScore = max(0, min(1.0, (
            cosineSimilarity(userSpine, refSpine) +
            abs(cosineSimilarity(userShoulderLine, refShoulders)) +
            cosineSimilarity(userArmL, refArmL) +
            cosineSimilarity(userArmR, refArmR)
        ) / 4.0))
        
        return PostureEvaluation(
            spineError: spineError,
            shoulderError: shoulderError,
            armError: armError,
            hipError: hipError,
            kneeError: kneeError,
            overallCosineSimilarity: shapeScore
        )
    }
    
    // MARK: - Geometry Utilities
    
    private static func vector(from a: CGPoint?, to b: CGPoint?) -> CGPoint {
        guard let a = a, let b = b else { return CGPoint(x: 0.0, y: 1.0) } // generic fallback to prevent crash
        return CGPoint(x: b.x - a.x, y: b.y - a.y)
    }
    
    private static func distance(_ a: CGPoint, _ b: CGPoint) -> Double {
        let dx = a.x - b.x
        let dy = a.y - b.y
        return sqrt(Double(dx * dx + dy * dy))
    }
    
    private static func cosineSimilarity(_ v1: CGPoint, _ v2: CGPoint) -> Double {
        let dot = Double(v1.x * v2.x + v1.y * v2.y)
        let mag1 = sqrt(Double(v1.x * v1.x + v1.y * v1.y))
        let mag2 = sqrt(Double(v2.x * v2.x + v2.y * v2.y))
        
        guard mag1 > 0 && mag2 > 0 else { return 0.0 }
        return max(-1.0, min(1.0, dot / (mag1 * mag2)))
    }
    
    private func clamp(_ value: Double, min minVal: Double, max maxVal: Double) -> Double {
        return max(minVal, min(maxVal, value))
    }
    
    // Fallback for debugging when zero frame data exists
    private func generateFallbackScore(url: URL?) -> ScoreResult {
        ScoreResult(
            graceScore: 0, postureAccuracy: 0, stepAccuracy: 0, timingPrecision: 0,
            strongestRegion: "None", weakestRegion: "None", timelineDots: [],
            jointAlignment: 0, balanceStability: 0, rhythmSync: 0, movementSmoothness: 0,
            detectedStep: "No Data", stabilityLabel: "N/A", mlPostureLabel: "N/A",
            isInsufficientData: true, videoURL: url
        )
    }
}
