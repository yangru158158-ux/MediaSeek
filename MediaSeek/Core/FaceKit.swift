import Foundation
import CoreML
import Vision
import CoreGraphics
import Accelerate

/// 人脸嵌入器:insightface MobileFaceNet(ArcFace 系,512 维)。
/// 检测/关键点用系统 Vision(免费);本模型只负责「这张脸是谁」的身份向量。
/// 预处理约定(insightface 官方):RGB、(px-127.5)/128、112×112;
/// 输出未归一化,MLModel.runEmbedding 统一归一化后点积即余弦。
final class FaceEmbedder {
    let space = "face"
    private let model: MLModel
    private let inputName: String
    private let outputName: String

    init(modelURL: URL, inputName: String, outputName: String) throws {
        // 批157:加载耗时记账(与另两个模型同一本账)
        let t0 = Date()
        self.model = try MLModel(contentsOf: modelURL, configuration: ModelLoadTiming.configuration())
        ModelLoadTiming.log("ArcFace", "打开模型", from: t0)
        self.inputName = inputName
        self.outputName = outputName
    }

    /// 已对齐的 112×112 人脸图 → 归一化身份向量。
    /// draw 前翻转 CTM:让 buf 第 0 行=图顶行(张量行主序与标准图像一致;
    /// identity CTM 下 CG 会把源图底行画到 row0=上下颠倒,ArcFace 精度会掉)
    func embed(aligned: CGImage) throws -> [Float] {
        let side = 112
        var buf = [UInt8](repeating: 0, count: side * side * 4)
        guard let ctx = CGContext(data: &buf, width: side, height: side,
                                  bitsPerComponent: 8, bytesPerRow: side * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw MSError("人脸图上下文创建失败")
        }
        ctx.interpolationQuality = .high
        ctx.draw(aligned, in: CGRect(x: 0, y: 0, width: side, height: side))
        let plane = side * side
        var out = [Float](repeating: 0, count: plane * 3)
        for p in 0..<plane {
            let i = p * 4
            out[p] = (Float(buf[i]) - 127.5) / 128.0
            out[plane + p] = (Float(buf[i + 1]) - 127.5) / 128.0
            out[plane * 2 + p] = (Float(buf[i + 2]) - 127.5) / 128.0
        }
        let arr = try MLMultiArray(shape: [1, 3, NSNumber(value: side), NSNumber(value: side)],
                                   dataType: .float32)
        let ptr = arr.dataPointer.assumingMemoryBound(to: Float.self)
        out.withUnsafeBufferPointer { src in
            _ = memcpy(ptr, src.baseAddress, out.count * MemoryLayout<Float>.size)
        }
        let t0 = Date()
        let v = try model.runEmbedding(inputs: [inputName: arr], outputName: outputName)
        ModelLoadTiming.firstInference("ArcFace", from: t0)
        return v
    }
}

/// 人脸检测与 ArcFace 标准对齐。
/// 对齐用手动相似变换逆映射 + 双线性采样,不经 CGContext CTM——
/// 132 版用 CTM 复合实现,变换顺序写反+关键点 y 轴未翻转,所有对齐输出
/// 都被映射到画布外(纯黑 112×112),全部人脸嵌入相同、36 张脸归一组(用户实锤)。
enum FaceKit {
    /// ArcFace 112×112 五点模板双眼参数(insightface arcface_dst,
    /// 标准图像坐标:原点左上、y 向下)。眼中点 (55.9132, 51.5989),瞳距 35.2372
    private static let eyeMid = CGPoint(x: 55.9132, y: 51.5989)
    private static let eyeDistance: CGFloat = 35.2372

    /// 检测人脸(带关键点)。VNDetectFaceLandmarksRequest 自带检测步,
    /// 结果同时含外接框与五官区域;一张合照最多取 maxFaces 张脸,防群照拖垮索引。
    /// 三道质量闸门(154 用户实测「打印脸巨簇」的根治:截图小头像/模糊脸/大侧脸
    /// 在嵌入空间互相相似,自己凝成内部一致的「假人物」——任何簇级统计都杀不死
    /// 一个真紧致簇,必须在入库源头拦截;Immich 等成熟方案同款思路=嵌入前过滤):
    /// ① 小脸:外接框宽 < minFacePx 像素跳过(对齐图分辨率不足)
    /// ② 姿态:|yaw| > maxYawDeg 跳过(VNFaceObservation.yaw 官方姿态角,
    ///    弧度;大侧脸对齐后 ArcFace 区分度差,只会污染真人簇;无姿态数据不拦)
    /// ③ 质量分:VNDetectFaceCaptureQualityRequest(iOS 13+,苹果官方人脸采集
    ///    质量分 0-1,综合清晰度/光照/姿态/遮挡)低于 minQuality 跳过;
    ///    质量请求失败/单脸无质量值不拦(保守放行,不因闸门误杀全部)
    /// 批183(用户 2026-11-30「好的按你主意做」):三道闸门的数值改从 FaceGatePolicy 取(质量分 0.35→0.25、
    /// 偏转 45°→60°,小脸线不变)——取证:牌上写有人的照片 69% 一张脸都没存,过姿态关的脸有一半以上是被
    /// 质量分挡掉的。显式传参的调用方(detectUnion:质量 0、偏转 360°)不受影响
    static func detect(cg: CGImage, maxFaces: Int = 8, minFacePx: Int = FaceGatePolicy.minFacePx,
                       minQuality: Float = FaceGatePolicy.minQuality,
                       maxYawDeg: Double = FaceGatePolicy.maxYawDeg) -> [VNFaceObservation] {
        let request = VNDetectFaceLandmarksRequest()
        let handler = VNImageRequestHandler(cgImage: cg, options: [:])
        do {
            try handler.perform([request])
            let minW = CGFloat(minFacePx) / CGFloat(max(cg.width, 1))
            var faces = (request.results ?? []).filter { $0.boundingBox.width >= minW }
            let maxYaw = maxYawDeg * Double.pi / 180
            faces = faces.filter { obs in
                guard let yaw = obs.yaw?.doubleValue else { return true }
                return abs(yaw) <= maxYaw
            }
            if !faces.isEmpty, minQuality > 0 {
                let q = VNDetectFaceCaptureQualityRequest()
                q.inputFaceObservations = faces
                // 质量请求的返回是新观测对象,可能不带 landmarks(对齐需要),
                // 不能拿返回值替换原观测——按 boundingBox 回配质量值,原观测保留
                if (try? handler.perform([q])) != nil, let scored = q.results {
                    func sameBox(_ a: CGRect, _ b: CGRect) -> Bool {
                        abs(a.minX - b.minX) < 1e-4 && abs(a.minY - b.minY) < 1e-4
                            && abs(a.width - b.width) < 1e-4 && abs(a.height - b.height) < 1e-4
                    }
                    faces = faces.filter { obs in
                        guard let so = scored.first(where: { sameBox($0.boundingBox, obs.boundingBox) })
                        else { return true }   // 没匹配到质量值:不拦(保守放行)
                        // Xcode 26 SDK 里 faceCaptureQuality 已是 Float(旧 SDK 为
                        // NSNumber)——用桥接转型两种声明都编译通过;无质量值放行
                        if let v = so.faceCaptureQuality as? Float, v < minQuality { return false }
                        return true
                    }
                }
            }
            return Array(faces.prefix(maxFaces))
        } catch {
            return []
        }
    }

    /// VNDetectFaceRectanglesRequest 无闸门脸检(与 landmarks 版是两个检测器):
    /// 只框脸不做关键点拟合,贴脸/侧脸/边缘脸的检出率通常高于 landmarks 版。
    /// 170 实测双人自拍『≥30px 检出 1 脸』即 landmarks 版漏检——双通道并集
    /// 由 detectUnion 承担,这里只提供第二通道。
    static func detectFaceRectangles(cg: CGImage, minFacePx: Int) -> [VNFaceObservation] {
        let request = VNDetectFaceRectanglesRequest()
        let handler = VNImageRequestHandler(cgImage: cg, options: [:])
        do { try handler.perform([request]) } catch { return [] }
        let minW = CGFloat(minFacePx) / CGFloat(max(cg.width, 1))
        return (request.results ?? []).filter { $0.boundingBox.width >= minW }
    }

    /// 批182(用户 2026-11-30:「必须有数据支撑,你可以输出更多调试信息」):归组取证的抽检——同一张图走一遍入库
    /// 同款的三道闸门(detect:小脸 / 姿态 / 质量分,数值取 FaceGatePolicy,批183 起质量 0.25、偏转 60°),
    /// 报告每道闸门后还剩几张脸,以及过了尺寸关的每张脸的宽度(占图宽 %)、偏转角(度;-999 = 没有姿态数据)、
    /// 质量分(-1 = 没有质量值,入库时放行)。
    /// 两个检测器不加闸门的计数一起给(landmarks = 关键点检测器;rectangles = 数人头检测器 ≥30px):
    /// 「牌上有人、库里却没脸」的照片是被闸门挡了、还是根本没检出,一眼可辨。只记录,不入库
    static func gateProbe(cg: CGImage) -> (landmarks: Int, rectangles: Int, afterSize: Int, afterYaw: Int, afterQuality: Int,
                                           widthsPct: [Int], yawsDeg: [Int], qualities: [Int]) {
        let request = VNDetectFaceLandmarksRequest()
        let handler = VNImageRequestHandler(cgImage: cg, options: [:])
        do {
            try handler.perform([request])
            let all = request.results ?? []
            let minW = CGFloat(FaceGatePolicy.minFacePx) / CGFloat(max(cg.width, 1))
            let sized = all.filter { $0.boundingBox.width >= minW }
            let yawked = sized.filter { obs in
                guard let yaw = obs.yaw?.doubleValue else { return true }
                return abs(yaw) <= FaceGatePolicy.maxYawDeg * Double.pi / 180
            }
            var qualities: [Int] = []
            var kept = 0
            if !yawked.isEmpty {
                let q = VNDetectFaceCaptureQualityRequest()
                q.inputFaceObservations = yawked
                if (try? handler.perform([q])) != nil, let scored = q.results {
                    func sameBox(_ a: CGRect, _ b: CGRect) -> Bool {
                        abs(a.minX - b.minX) < 1e-4 && abs(a.minY - b.minY) < 1e-4
                            && abs(a.width - b.width) < 1e-4 && abs(a.height - b.height) < 1e-4
                    }
                    for obs in yawked {
                        if let so = scored.first(where: { sameBox($0.boundingBox, obs.boundingBox) }),
                           let v = so.faceCaptureQuality as? Float {
                            qualities.append(Int((v * 100).rounded()))
                            if v >= FaceGatePolicy.minQuality { kept += 1 }
                        } else {
                            qualities.append(-1)   // 没匹配到质量值:入库时放行(detect 同规)
                            kept += 1
                        }
                    }
                } else {
                    kept = yawked.count   // 质量请求失败:入库时保守放行(detect 同规)
                }
            }
            let widths = sized.map { Int(($0.boundingBox.width * 100).rounded()) }
            let yaws = sized.map { obs in
                obs.yaw.map { Int(($0.doubleValue * 180 / Double.pi).rounded()) } ?? -999
            }
            return (landmarks: all.count, rectangles: detectFaceRectangles(cg: cg, minFacePx: 30).count,
                    afterSize: sized.count, afterYaw: yawked.count, afterQuality: min(kept, 8),
                    widthsPct: widths, yawsDeg: yaws, qualities: qualities)
        } catch {
            return (0, 0, 0, 0, 0, [], [], [])
        }
    }

    /// 复检脸检测双通道并集:rectangles(数人头检测器)+ landmarks(关键点
    /// 检测器),IoU>0.5 去重、保留带 landmarks 的观测;rectangles-only 的脸
    /// 走 alignedFace 的无关键点退化对齐(外接框 1.4 倍中心方形)。返回并集
    /// 与两通道各自计数(诊断用:下轮一张截图即知两检测器各回了几张脸)。
    static func detectUnion(cg: CGImage, maxFaces: Int = 12, minFacePx: Int = 30)
        -> (faces: [VNFaceObservation], rectCount: Int, landmarkCount: Int) {
        let lm = detect(cg: cg, maxFaces: maxFaces, minFacePx: minFacePx,
                        minQuality: 0, maxYawDeg: 360)
        let rect = detectFaceRectangles(cg: cg, minFacePx: minFacePx)
        // landmarks-only 幻觉脸闸门(第二十五批):rect(数人头检测器)没看见、
        // 只有关键点检测器单独"看见"的脸,大多是树皮/纹理/图案上的幻觉拟合
        // ——实测程玉婷单人+树被并出第二张脸(rect 1/关键点 2)、以 0.60 强认
        // 到未命名簇,单人照进「程玉婷×未命名」。这类脸过一道质量闸门(数值见 FaceGatePolicy.landmarkOnlyMinQuality,
        // 故意比入库线严;无质量值保守放行)。rect-only 与双通道脸保持无闸门(168 起的糊脸同伴救援路径,一步不让)
        func rectSaw(_ f: VNFaceObservation) -> Bool {
            rect.contains { iou($0.boundingBox, f.boundingBox) > 0.5 }
        }
        var kept = lm.filter(rectSaw)
        let lmOnly = lm.filter { !rectSaw($0) }
        if !lmOnly.isEmpty {
            let q = VNDetectFaceCaptureQualityRequest()
            q.inputFaceObservations = lmOnly
            let handler = VNImageRequestHandler(cgImage: cg, options: [:])
            if (try? handler.perform([q])) != nil, let scored = q.results {
                func sameBox(_ a: CGRect, _ b: CGRect) -> Bool {
                    abs(a.minX - b.minX) < 1e-4 && abs(a.minY - b.minY) < 1e-4
                        && abs(a.width - b.width) < 1e-4 && abs(a.height - b.height) < 1e-4
                }
                for f in lmOnly {
                    // 没匹配到质量值:不拦(保守放行,与 detect 一致)
                    if let so = scored.first(where: { sameBox($0.boundingBox, f.boundingBox) }),
                       let v = so.faceCaptureQuality as? Float, v < FaceGatePolicy.landmarkOnlyMinQuality { continue }
                    kept.append(f)
                }
            } else {
                kept.append(contentsOf: lmOnly)   // 质量请求失败:保守放行
            }
        }
        var union = kept
        for r in rect where !kept.contains(where: { iou($0.boundingBox, r.boundingBox) > 0.5 }) {
            union.append(r)
        }
        // 大脸在前:主角级 30% 过滤以最大脸为基准,与既有规则一致
        union.sort { $0.boundingBox.width > $1.boundingBox.width }
        return (Array(union.prefix(maxFaces)), rect.count, lm.count)
    }

    /// 归一化框 IoU(并集去重用)
    static func iou(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let i = a.intersection(b)
        guard !i.isNull, i.width > 0, i.height > 0 else { return 0 }
        let inter = i.width * i.height
        return inter / (a.width * a.height + b.width * b.height - inter)
    }

    /// 人体检测(躯干兜底):VNDetectHumanRectanglesRequest 上半身+全身两种
    /// 模式并跑,去重交给 FaceRecoveryPolicy.mergedBodyBoxes(IoU>0.5 近重合
    /// + 交叠≥较小框 60% 嵌套——同人上半身框嵌在全身框上部,IoU 常只有
    /// 0.35-0.5,第十一批前漏去重把单人照数成 2 个躯干)。只数身体不认
    /// 身份——167 实测漏径:合影第二人被脸检整个漏检(侧脸/遮挡/动感
    /// 模糊),躯干是最后的几何证据通道。
    /// ⚠️ 单一模式各有盲区(实测互为镜像):全身模式(upperBodyOnly=false)
    /// 对自拍/半身构图整张漏检(人只有上半身在画面里);上半身模式对
    /// 弯腰/躺姿/身体被裁切的构图漏检(170 实测双人照『躯干1个/主角级1』=
    /// 上半身模式也只框出一人)。并集只增不减。请求失败返回空(保守不判)。
    /// 调用方按 FaceRecoveryPolicy.significantBodyCount 筛同伴级躯干。
    static func detectHumans(cg: CGImage) -> [CGRect] {
        var boxes: [CGRect] = []
        for upper in [true, false] {
            let request = VNDetectHumanRectanglesRequest()
            request.upperBodyOnly = upper
            let handler = VNImageRequestHandler(cgImage: cg, options: [:])
            if (try? handler.perform([request])) != nil {
                boxes.append(contentsOf: (request.results ?? []).map { $0.boundingBox })
            }
        }
        return FaceRecoveryPolicy.mergedBodyBoxes(boxes)
    }

    /// 按双眼做相似变换对齐(双眼转水平、瞳距缩放到模板值、眼中点平移到模板位)。
    /// ⚠️ 眼位按 x 坐标排序,不信任 Vision 的 leftEye/rightEye 命名——该命名是
    /// 「人自己的左右眼」还是「图像观察者左右」官方文档不明,拿反了会把脸
    /// 旋转 180° 倒立,ArcFace 只认正立对齐脸、区分度崩塌(135 用户实测
    /// 不同性别证件/文字截图/多人生活照聚成 128 张大杂烩组)。
    /// 无关键点时退化为外接框放大 40% 的中心方形。
    static func alignedFace(source: CGImage, observation: VNFaceObservation) -> CGImage? {
        if let lm = observation.landmarks,
           let le = centroid(lm.leftEye, imageSize: source, box: observation.boundingBox),
           let re = centroid(lm.rightEye, imageSize: source, box: observation.boundingBox) {
            return aligned(source: source, leftEye: le, rightEye: re)   // aligned 内部按 x 排序,免疫命名歧义
        }
        let w = CGFloat(source.width), h = CGFloat(source.height)
        let bb = observation.boundingBox   // Vision 归一化坐标,原点左下
        let sidePx = min(max(bb.width * w, bb.height * h) * 1.4, min(w, h))
        let cx = bb.midX * w
        let cy = (1 - bb.midY) * h         // 左下原点 → 顶行原点
        let x0 = cx - sidePx / 2, y0 = cy - sidePx / 2
        guard let (sw, sh, buf) = rgbaBuffer(of: source) else { return nil }
        return warp(width: sw, height: sh, buf: buf) { x, y in
            (x0 + (x + 0.5) / 112 * sidePx, y0 + (y + 0.5) / 112 * sidePx)
        }
    }

    /// 纯几何对齐核心(CI 几何测试直接调用):双眼像素坐标(顶行原点 y 向下)
    /// → 112×112 模板位。逆映射:src = mid + R(θ)·((dst - eyeMid)/s),
    /// s = 模板瞳距/实际瞳距,R 把输出水平基向量转到源图双眼方向。
    /// 眼位先按 x 排序:调用方(或 Vision 命名)把左右眼对调也不影响——
    /// 图像上靠左的眼必须画到模板 x=38 侧,对调会把脸旋转 180° 倒立
    static func aligned(source: CGImage, leftEye le: CGPoint, rightEye re: CGPoint) -> CGImage? {
        guard let (sw, sh, buf) = rgbaBuffer(of: source) else { return nil }
        let eyeL = le.x <= re.x ? le : re
        let eyeR = le.x <= re.x ? re : le
        let mid = CGPoint(x: (eyeL.x + eyeR.x) / 2, y: (eyeL.y + eyeR.y) / 2)
        let dx = eyeR.x - eyeL.x, dy = eyeR.y - eyeL.y
        let dist = max(hypot(dx, dy), 1)
        let s = eyeDistance / dist
        let c = dx / dist, sn = dy / dist
        return warp(width: sw, height: sh, buf: buf) { x, y in
            let ox = (x + 0.5 - eyeMid.x) / s
            let oy = (y + 0.5 - eyeMid.y) / s
            return (mid.x + c * ox - sn * oy, mid.y + sn * ox + c * oy)
        }
    }

    /// 关键点区域质心。⚠️ Vision 的 normalizedPoints 是「人脸框内归一化坐标」
    /// (0-1 相对 boundingBox),不是整图归一化——直接乘整图宽高会把眼睛算到
    /// 脸框外(实测 2687px 宽图:框宽 771px,算出的眼距 922px>框宽),且脸在
    /// 照片里的位置/大小不同错法不同,嵌入近乎随机:同人分低、跨人偶然高分,
    /// 人物归组从第一版起混人、换 r50 也救不了的真根因(e2e 实测 同人 0.244
    /// < 跨人 0.562)。正确换算:图内坐标(原点左下)= box.origin + n*box.size,
    /// 再翻到顶行原点:y_top = H - y_bottom
    private static func centroid(_ region: VNFaceLandmarkRegion2D?, imageSize: CGImage,
                                 box: CGRect) -> CGPoint? {
        guard let pts = region?.normalizedPoints, !pts.isEmpty else { return nil }
        var sumX: CGFloat = 0, sumY: CGFloat = 0
        for p in pts { sumX += p.x; sumY += p.y }
        let nx = sumX / CGFloat(pts.count)
        let ny = sumY / CGFloat(pts.count)
        let x = (box.minX + nx * box.width) * CGFloat(imageSize.width)
        let yBottom = (box.minY + ny * box.height) * CGFloat(imageSize.height)
        return CGPoint(x: x, y: CGFloat(imageSize.height) - yBottom)
    }

    /// 源图解码为 RGBA 缓冲(行主序 = 顶行起、y 向下,与采样坐标一致)。
    /// 实测(CI 几何测试校准):纯 CGBitmapContext 里 draw 在 identity CTM 下
    /// 本就不翻转(翻转坑在 UIKit 交互场景),再加纠偏翻转反而上下颠倒
    private static func rgbaBuffer(of image: CGImage) -> (Int, Int, [UInt8])? {
        let w = image.width, h = image.height
        var buf = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(data: &buf, width: w, height: h,
                                  bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return (w, h, buf)
    }

    /// 通用重采样:对 112×112 每个输出像素,经 map 逆映射到源图坐标,双线性采样;
    /// 越界填黑(ArcFace 对齐的边界约定)。map 的输入输出均为顶行原点坐标。
    /// out 的 y=0 行即对齐输出的显示顶行;bitmap row0 → CGImage 显示顶行,直接出图
    private static func warp(width: Int, height: Int, buf: [UInt8],
                             map: (CGFloat, CGFloat) -> (CGFloat, CGFloat)) -> CGImage? {
        let side = 112
        var out = [UInt8](repeating: 0, count: side * side * 4)
        let fw = CGFloat(width), fh = CGFloat(height)
        for y in 0..<side {
            for x in 0..<side {
                let (sx, sy) = map(CGFloat(x), CGFloat(y))
                let x0 = floor(sx - 0.5), y0 = floor(sy - 0.5)
                let fx = sx - 0.5 - x0, fy = sy - 0.5 - y0
                var r = Float(0), g = Float(0), b = Float(0), wsum = Float(0)
                for cy2 in 0...1 {
                    for cx2 in 0...1 {
                        let px = x0 + CGFloat(cx2), py = y0 + CGFloat(cy2)
                        guard px >= 0, px < fw, py >= 0, py < fh else { continue }
                        let wgt = Float((cx2 == 0 ? 1 - fx : fx) * (cy2 == 0 ? 1 - fy : fy))
                        let i = (Int(py) * width + Int(px)) * 4
                        r += Float(buf[i]) * wgt
                        g += Float(buf[i + 1]) * wgt
                        b += Float(buf[i + 2]) * wgt
                        wsum += wgt
                    }
                }
                let o = (y * side + x) * 4
                if wsum > 0 {   // 完全越界 = 黑边(0)
                    out[o] = UInt8(r / wsum)
                    out[o + 1] = UInt8(g / wsum)
                    out[o + 2] = UInt8(b / wsum)
                }
                out[o + 3] = 255
            }
        }
        var src = out
        guard let ctx = CGContext(data: &src, width: side, height: side,
                                  bitsPerComponent: 8, bytesPerRow: side * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        return ctx.makeImage()
    }
}
