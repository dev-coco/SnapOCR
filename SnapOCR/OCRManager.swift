import Foundation
import Cocoa
import Vision

class OCRManager {
    static let shared = OCRManager()
    
    // 获取当前设备 Vision 框架支持识别的所有语言列表
    static func getSupportedLanguages() -> [String] {
        let request = VNRecognizeTextRequest()
        return (try? request.supportedRecognitionLanguages()) ?? ["zh-Hans", "en-US"]
    }

    // 获取默认识别语言
    static func getDefaultLanguage() -> String {
        let supported = getSupportedLanguages()
        if let preferred = Locale.preferredLanguages.first,
           let matched = Bundle.preferredLocalizations(from: supported, forPreferences: [preferred]).first {
            return matched
        }
        return supported.first ?? "en-US"
    }

    // 检测是否是 macOS 27 版本
    private static func isMacOS27() -> Bool {
        return ProcessInfo.processInfo.operatingSystemVersion.majorVersion == 27
    }
    
    // 截图流程
    func takeScreenshotAndProcess() {
        // 检查是否有权限
        if !checkScreenRecordingPermission() {
            requestScreenRecordingPermission()
            return
        }
        
        // 调用系统截图
        let task = Process()
        task.launchPath = "/usr/sbin/screencapture"
        task.arguments = ["-i", "-c"]
        
        // 截图完成后回调
        task.terminationHandler = { _ in
            DispatchQueue.main.async {
                // 获取截图的图片数据
                if let image = NSPasteboard.general.readObjects(forClasses: [NSImage.self], options: nil)?.first as? NSImage {
                    self.recognizeText(from: image)
                }
            }
        }
        task.launch()
    }
    
    // OCR 识别
    private func recognizeText(from image: NSImage) {
        //  macOS 27 或更高版本交给子进程识别, 子进程崩坏或卡死不会影响主进程
        if ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27 {
            // 转换图片数据
            guard let tiff = image.tiffRepresentation,
                  let rep = NSBitmapImageRep(data: tiff),
                  let png = rep.representation(using: .png, properties: [:]),
                  let exe = Bundle.main.executableURL else { return }

            // 临时文件
            let tmp = FileManager.default.temporaryDirectory
                .appendingPathComponent("snapocr_\(UUID().uuidString).png")
            try? png.write(to: tmp)

            // 配置 OCR 请求参数
            let lang = UserDefaults.standard.string(forKey: "ocrLanguage") ?? OCRManager.getDefaultLanguage()
            // 读取设置中是否开启了 保留换行
            let keepLineBreaks = UserDefaults.standard.bool(forKey: "keepLineBreaks")

            // 将 OCR 任务放到全局后台线程执行
            DispatchQueue.global(qos: .userInitiated).async {
                // 创建子进程
                let task = Process()
                task.executableURL = exe
                // 设置进程参数
                task.arguments = ["--ocr", tmp.path, lang]
                
                // 创建管道，接收数据
                let pipe = Pipe()
                task.standardOutput = pipe
                task.standardError = FileHandle.nullDevice

                // 记录任务开始时间
                let start = Date()
                do {
                    // 启动 OCR 子进程
                    try task.run()
                } catch {
                    // 子进程启动失败，移除临时文件
                    try? FileManager.default.removeItem(at: tmp)
                    return
                }
                // 30 秒超时保护
                let pid = task.processIdentifier
                let killer = DispatchWorkItem {
                    if task.isRunning {
                        // 结束进程
                        kill(pid, SIGKILL)
                    }
                }
                
                // 将超时任务提交到全局队列
                // 从子进程启动后开始计时，30 秒后执行超时检查
                DispatchQueue.global().asyncAfter(deadline: .now() + 30, execute: killer)

                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                task.waitUntilExit()
                // 取消超时任务
                killer.cancel()
                // 移除临时文件
                try? FileManager.default.removeItem(at: tmp)

                let lines = (try? JSONDecoder().decode([String].self, from: data)) ?? []
                
                // 提取识别到的文字
                // 如果不保留换行，把换行符替换为空格
                let text = lines.joined(separator: keepLineBreaks ? "\n" : " ")
                
                // 如果没有识别到有效文字，直接结束任务
                guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return
                }

                // 弹出 Toast 提示
                DispatchQueue.main.async {
                    self.copyToPasteboard(text: text)
                    ToastWindowController.shared.showToast(message: "复制到剪贴板", icon: "👍")
                }
            }
            return
        }

        // 将 NSImage 转换为 Vision 框架支持的 CIImage 格式
        guard let tiffData = image.tiffRepresentation,
              let ciImage = CIImage(data: tiffData) else { return }
        
        // 创建图像请求处理器
        let handler = VNImageRequestHandler(ciImage: ciImage, options: [:])
        
        // 创建 OCR 请求
        let request = VNRecognizeTextRequest { request, _ in
            // 获取识别结果
            guard let observations = request.results as? [VNRecognizedTextObservation],
                  !observations.isEmpty else { return }
            
            // 读取设置中是否开启了“保留换行”
            let keepLineBreaks = UserDefaults.standard.bool(forKey: "keepLineBreaks")
            // let separator = keepLineBreaks ? "\n" : " "
            
            // 提取识别到的文字
            // 如果不保留换行，把换行符替换为空格
            let recognizedString = observations.compactMap { observation in
                observation.topCandidates(1).first?.string
            }.joined(separator: keepLineBreaks ? "\n" : " ")
            
            // 弹出 Toast 提示
            if !recognizedString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                self.copyToPasteboard(text: recognizedString)
                DispatchQueue.main.async {
                    ToastWindowController.shared.showToast(message: "复制到剪贴板", icon: "👍")
                }
            }
        }

        // macOS 27 版本使用旧版本 Revision 2，因为新版本有 CJK 模型识别问题
        // revision 必须在设置 recognitionLanguages 之前指定
        if OCRManager.isMacOS27() {
            request.revision = VNRecognizeTextRequestRevision2
        }
        
        // 配置 OCR 请求参数
        let lang = UserDefaults.standard.string(forKey: "ocrLanguage") ?? OCRManager.getDefaultLanguage()
        request.recognitionLanguages = [lang] // 设置识别语言
        request.recognitionLevel = .accurate
        // 自动纠正
        request.usesLanguageCorrection = true
        
        // 执行 OCR 任务
        try? handler.perform([request])
    }

    
    // 写入剪切板
    private func copyToPasteboard(text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }
    
    // 检测是否有屏幕录制权限
    private func checkScreenRecordingPermission() -> Bool {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]
        return windows != nil && !windows!.isEmpty
    }

    // 请求权限
    private func requestScreenRecordingPermission() {
        DispatchQueue.main.async {
            let alert = NSAlert()
            alert.messageText = "需要屏幕录制权限"
            alert.informativeText = "MiniSniper 需要屏幕录制权限才能进行截图识别。\n\n请在系统设置中授予权限：\n系统设置 > 隐私与安全性 > 屏幕录制"
            alert.addButton(withTitle: "打开系统设置")
            alert.addButton(withTitle: "取消")
            if alert.runModal() == .alertFirstButtonReturn {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
            }
        }
    }

    // 执行图片识别文字任务
    static func runHelperIfNeeded() {
        // 获取传入的命令行参数
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--ocr"), args.count > i + 2 else {
            return
        }
        
        // 后台执行 OCR 辅助进程
        NSApp.setActivationPolicy(.prohibited)
        // 图片文件路径
        let path = args[i + 1]
        // OCR 识别语言
        let lang = args[i + 2]

        var lines: [String] = []
        
        // 读取图片数据，转换成 CIIamge
        if let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
           let ci = CIImage(data: data) {
            // 创建 Vision 图片识别
            let handler = VNImageRequestHandler(ciImage: ci, options: [:])
            // 创建 OCR 请求
            let request = VNRecognizeTextRequest()
            
            // macOS 27 版本使用旧版本 Revision 2，因为新版本有 CJK 模型识别问题
            if ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27 {
                request.revision = VNRecognizeTextRequestRevision2
            }
            // 识别语言
            request.recognitionLanguages = [lang]
            request.recognitionLevel = .accurate
            // 自动纠正
            request.usesLanguageCorrection = true
            do {
                // 执行 OCR 任务
                try handler.perform([request])
                lines = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
            } catch {
                FileHandle.standardError.write(Data("\(error)".utf8))
                exit(2) // 代表执行失败
            }
        }
        // 将 OCR 识别结果编码成 JSON 格式
        if let out = try? JSONEncoder().encode(lines) {
            FileHandle.standardOutput.write(out)
        }
        exit(0) // 代表执行成功
    }

}
