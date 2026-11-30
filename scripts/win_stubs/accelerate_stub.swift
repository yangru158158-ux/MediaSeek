// Accelerate 的桩,只给 Windows 本机的断言用(scripts\local_logic_tests.cmd 用 -I 指到它编出的模块,
// 再把它与被测代码一起编进测试程序)。CI(macOS)用真的 Accelerate,这个文件不参与。
// DuplicateScanner 只用到下面三个函数,按字面语义实现(逐元素循环),测试里的向量只有十几行,够用。
public typealias vDSP_Length = UInt

public enum vDSP {
    public static func dot(_ a: [Float], _ b: [Float]) -> Float {
        a.indices.reduce(0) { $0 + a[$1] * b[$1] }
    }
}

@inline(__always)
public func vDSP_dotpr(_ a: UnsafePointer<Float>, _ sa: Int,
                       _ b: UnsafePointer<Float>, _ sb: Int,
                       _ result: UnsafeMutablePointer<Float>, _ n: vDSP_Length) {
    var s: Float = 0
    var i = 0, j = 0
    for _ in 0..<Int(n) { s += a[i] * b[j]; i += sa; j += sb }
    result.pointee = s
}

@inline(__always)
public func vDSP_vadd(_ a: UnsafePointer<Float>, _ sa: Int,
                      _ b: UnsafePointer<Float>, _ sb: Int,
                      _ c: UnsafeMutablePointer<Float>, _ sc: Int, _ n: vDSP_Length) {
    var i = 0, j = 0, k = 0
    for _ in 0..<Int(n) { c[k] = a[i] + b[j]; i += sa; j += sb; k += sc }
}
