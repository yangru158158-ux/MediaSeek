// FaceRecoveryPolicy 的桩,只给 Windows 本机用(真文件依赖 CoreGraphics,本机编不了)。
// scripts\same_name_merge_test.swift 只测 DuplicateScanner.verifiedSameNameMerge,
// 它不调 FaceRecoveryPolicy;DuplicateScanner.mergeGroups 只在双峰拆分那一步调 bimodalHalves,测试不走那条路。
// CI(macOS)用真文件,这个文件不参与。
import Foundation

enum FaceRecoveryPolicy {
    static func bimodalHalves(_ vectors: [[Float]]) -> (a: [Int], b: [Int], centroidSim: Float)? { nil }
}
