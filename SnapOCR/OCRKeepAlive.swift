import Foundation
import Cocoa
import Vision

// 定时激活 OCR 识别，让 OCR 常驻
// 因为在 macOS 27 中存在 BUG，会导致首次使用加载很久，所以定时预先加载，保证每次都可用
final class OCRKeepAlive {
    static let shared = OCRKeepAlive()

    private var timer: Timer?
    // 每 30 分钟运行一次
    private let interval: TimeInterval = 30 * 60
    // 创建后台串行队列
    private let queue = DispatchQueue(
        label: "OCRKeepAlive.queue",
        qos: .utility
    )

    // 检测 macOS 27 版本
    private static func isMacOS27OrLater() -> Bool {
        return ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27
    }

    func start() {
        // macOS 27 以下不运行
        guard OCRKeepAlive.isMacOS27OrLater() else {
            return
        }
        // 防止重复启动定时器
        guard timer == nil else { return }

        // 启动时先执行一次
        runOnce()

        // 创建循环定时器
        let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            self?.runOnce()
        }
        
        // 将定时器添加到主线程 RunLoop
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }
    
    // OCR 预热
    private func runOnce() {
        // 将 OCR 预热任务提交到后台队列
        // 避免图片加载和 Vision OCR 识别占用主线程
        queue.async { [weak self] in
            guard let self = self else { return }

            // 转换图片数据
            guard let url = self.findDebugImage(),
                  let image = NSImage(contentsOf: url),
                  let tiffData = image.tiffRepresentation,
                  let ciImage = CIImage(data: tiffData) else {
                return
            }

            let handler = VNImageRequestHandler(ciImage: ciImage, options: [:])
            let request = VNRecognizeTextRequest()

            // revision 必须在设置 recognitionLanguages 之前指定
            request.revision = VNRecognizeTextRequestRevision2

            let lang = UserDefaults.standard.string(forKey: "ocrLanguage") ?? OCRManager.getDefaultLanguage()
            request.recognitionLanguages = [lang]
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = true

            do {
                try handler.perform([request])
            } catch {}
        }
    }

    // 使用本地测试图片
    private func findDebugImage() -> URL? {
        return Bundle.main.url(forResource: "debug", withExtension: "jpg")
    }

}
