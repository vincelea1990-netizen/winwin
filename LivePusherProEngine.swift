//
//  LivePusherProEngine.swift
//  LivePusherPro
//
//  采集与推流内核。
//  - 采集：我们自持 AVCaptureDevice 引用，自己控制对焦 / 曝光 / 变焦 / 补光 / 镜头切换
//  - 编码推流：HaishinKit（H.264 硬编 + RTMP 发送），关 B 帧、GOP 2s，保证快直播可播且不触发视频转码
//

import Foundation
import AVFoundation
import UIKit
import HaishinKit

@objcMembers
public class LPPEngine: NSObject {

    public static let shared = LPPEngine()

    /// 状态变化通知，LivePusherProModule 收到后通过 fireGlobalEvent 抛给 JS
    public static let stateNotification = Notification.Name("LPPEngineState")
    public static let statsNotification = Notification.Name("LPPEngineStats")

    // MARK: - 内部状态

    private var connection: RTMPConnection?
    private var stream: RTMPStream?
    private var hkView: HKView?
    private var previewContainer: UIView?
    private var currentDevice: AVCaptureDevice?
    private var currentPosition: AVCaptureDevice.Position = .back
    private var pushURL: String = ""
    private var publishedName: String = ""

    private var videoWidth: Int = 1080
    private var videoHeight: Int = 1920
    private var fps: Int = 30
    private var bitrateKbps: Int = 8000

    private var focusLocked = false
    private var exposureTimer: Timer?

    public private(set) var isPreviewing = false
    public private(set) var isPushing = false

    private override init() {
        super.init()
    }

    // MARK: - 预览

    /// 启动预览。options: width / height / fps / camera
    public func startPreview(_ options: [String: Any], completion: @escaping ([String: Any]) -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if let w = options["width"] as? Int { self.videoWidth = w }
            if let h = options["height"] as? Int { self.videoHeight = h }
            if let f = options["fps"] as? Int { self.fps = f }
            if let cam = options["camera"] as? String {
                self.currentPosition = (cam == "front") ? .front : .back
            }
            if let b = options["bitrate"] as? Int { self.bitrateKbps = b }

            do {
                try self.configureAudioSession()
                try self.buildStreamIfNeeded()
                try self.attachCamera(position: self.currentPosition)
                self.stream?.attachAudio(AVCaptureDevice.default(for: .audio))
                applyVideoSettings()
                self.stream?.captureSettings = [
                    .fps: Double(self.fps),
                    .sessionPreset: AVCaptureSession.Preset.hd1920x1080,
                    .isVideoMirrored: false,
                    .continuousAutofocus: false,   // 对焦由我们接管，避免和 SDK 抢设备锁
                    .continuousExposure: false
                ]
                self.installPreviewView()
                self.isPreviewing = true
                self.configureContinuousAutofocus()
                self.startExposureGuard()
                completion(["code": 0, "msg": "preview ready"])
                self.postState("previewing", 0, "")
            } catch {
                completion(["code": -1, "msg": error.localizedDescription])
                self.postState("error", -1, error.localizedDescription)
            }
        }
    }

    // MARK: - 推流

    public func startPush(_ options: [String: Any], completion: @escaping ([String: Any]) -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            guard let url = options["url"] as? String, !url.isEmpty else {
                completion(["code": -1, "msg": "推流地址为空"])
                return
            }
            guard let parsed = LPPEngine.parseRTMP(url) else {
                completion(["code": -1, "msg": "推流地址格式不对，需要 rtmp://"))
                return
            }
            do {
                try self.buildStreamIfNeeded()
                guard let connection = self.connection, let stream = self.stream else {
                    completion(["code": -1, "msg": "推流器未初始化"])
                    return
                }
                self.pushURL = url
                self.publishedName = parsed.streamName

                connection.connect(parsed.connectURL)
                stream.publish(parsed.streamName)
                self.isPushing = true
                completion(["code": 0, "msg": "pushing"])
                self.postState("connecting", 0, "")
            } catch {
                completion(["code": -1, "msg": error.localizedDescription])
                self.postState("error", -1, error.localizedDescription)
            }
        }
    }

    public func stopPush() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.stream?.close()
            self.connection?.close()
            self.isPushing = false
            self.postState("disconnected", 0, "")
        }
    }

    public func stopAll() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.stopExposureGuard()
            self.stream?.close()
            self.connection?.close()
            self.stream = nil
            self.connection = nil
            self.hkView?.removeFromSuperview()
            self.hkView = nil
            self.previewContainer?.removeFromSuperview()
            self.previewContainer = nil
            self.isPushing = false
            self.isPreviewing = false
            self.focusLocked = false
        }
    }

    // MARK: - 相机控制

    public func switchCamera(_ completion: @escaping ([String: Any]) -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            let target: AVCaptureDevice.Position = (self.currentPosition == .back) ? .front : .back
            do {
                try self.attachCamera(position: target)
                self.currentPosition = target
                self.focusLocked = false
                if target == .front { self.setTorchInternal(false) }
                self.configureContinuousAutofocus()
                completion(["code": 0, "msg": target == .front ? "front" : "back"])
            } catch {
                completion(["code": -1, "msg": error.localizedDescription])
            }
        }
    }

    public func setZoom(_ factor: CGFloat, completion: @escaping ([String: Any]) -> Void) {
        guard let device = currentDevice else {
            completion(["code": -1, "msg": "设备未就绪"]); return
        }
        let range = zoomRange(for: device)
        let clamped = min(max(factor, range.min), range.max)
        do {
            try device.lockForConfiguration()
            device.videoZoomFactor = clamped
            device.unlockForConfiguration()
            completion(["code": 0, "zoom": Double(clamped)])
        } catch {
            completion(["code": -1, "msg": "变焦失败：\(error.localizedDescription)"])
        }
    }

    public func getZoomRange(_ completion: @escaping ([String: Any]) -> Void) {
        guard let device = currentDevice else {
            completion(["code": -1]); return
        }
        let r = zoomRange(for: device)
        completion([
            "code": 0,
            "min": Double(r.min),
            "max": Double(r.max),
            "optical": Double(r.optical),
            "factor": Double(device.videoZoomFactor)
        ])
    }

    /// 点击对焦，x / y 为 0~1 归一化坐标
    public func tapFocus(x: CGFloat, y: CGFloat, completion: @escaping ([String: Any]) -> Void) {
        guard let device = currentDevice else {
            completion(["code": -1, "msg": "设备未就绪"]); return
        }
        do {
            try device.lockForConfiguration()
            if device.isFocusPointOfInterestSupported {
                device.focusPointOfInterest = CGPoint(x: min(max(x, 0), 1), y: min(max(y, 0), 1))
                device.focusMode = .autoFocus
            }
            if device.isExposurePointOfInterestSupported {
                device.exposurePointOfInterest = device.focusPointOfInterest
                device.exposureMode = .autoExpose
            }
            device.unlockForConfiguration()
            focusLocked = true
            // 1.5 秒后转回连续对焦，避免珠宝移动后一直虚
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.configureContinuousAutofocus()
            }
            completion(["code": 0])
        } catch {
            completion(["code": -1, "msg": error.localizedDescription])
        }
    }

    public func resetContinuousFocus() {
        focusLocked = false
        configureContinuousAutofocus()
    }

    public func setExposureBias(_ bias: Float, completion: @escaping ([String: Any]) -> Void) {
        guard let device = currentDevice else {
            completion(["code": -1]); return
        }
        do {
            try device.lockForConfiguration()
            if device.isExposureModeSupported(.continuousAutoExposure) {
                device.exposureMode = .continuousAutoExposure
            }
            let maxBias = device.maxExposureTargetBias
            device.setExposureTargetBias(min(max(bias, -maxBias), maxBias), completionHandler: nil)
            device.unlockForConfiguration()
            completion(["code": 0, "bias": Double(bias)])
        } catch {
            completion(["code": -1, "msg": error.localizedDescription])
        }
    }

    public func setTorch(_ on: Bool, completion: @escaping ([String: Any]) -> Void) {
        setTorchInternal(on)
        completion(["code": 0])
    }

    public func setMuted(_ muted: Bool) {
        if muted {
            stream?.attachAudio(nil)
        } else {
            stream?.attachAudio(AVCaptureDevice.default(for: .audio))
        }
    }

    public func setVideoConfig(_ cfg: [String: Any], completion: @escaping ([String: Any]) -> Void) {
        if let w = cfg["width"] as? Int { videoWidth = w }
        if let h = cfg["height"] as? Int { videoHeight = h }
        if let f = cfg["fps"] as? Int { fps = f }
        if let b = cfg["bitrate"] as? Int { bitrateKbps = b }
        applyVideoSettings()
        completion(["code": 0, "width": videoWidth, "height": videoHeight, "fps": fps, "bitrate": bitrateKbps])
    }

    public func status() -> [String: Any] {
        var d: [String: Any] = [
            "previewing": isPreviewing,
            "pushing": isPushing,
            "width": videoWidth,
            "height": videoHeight,
            "fps": fps,
            "bitrate": bitrateKbps,
            "camera": currentPosition == .front ? "front" : "back"
        ]
        if let device = currentDevice { d["zoom"] = Double(device.videoZoomFactor) }
        return d
    }

    // MARK: - 内部实现

    private func buildStreamIfNeeded() throws {
        if stream != nil { return }
        let conn = RTMPConnection()
        let s = RTMPStream(connection: conn)
        s.delegate = self
        connection = conn
        stream = s
    }

    private func applyVideoSettings() {
        guard let stream = stream else { return }
        stream.videoSettings = [
            .width: videoWidth,
            .height: videoHeight,
            .bitrate: bitrateKbps,
            .profileLevel: kVTProfileLevel_H264_Main_AutoLevel,
            .maxKeyFrameIntervalDuration: 2   // GOP 2s，快直播建议值
        ]
        stream.audioSettings = [
            .bitrate: 128,
            .sampleRate: 44100
        ]
    }

    private func attachCamera(position: AVCaptureDevice.Position) throws {
        guard let device = LPPEngine.pickDevice(position: position) else {
            throw NSError(domain: "LPP", code: -2,
                          userInfo: [NSLocalizedDescriptionKey: "找不到可用摄像头"])
        }
        currentDevice = device
        try device.lockForConfiguration()
        applyBestFormat(device)
        device.unlockForConfiguration()
        stream?.attachCamera(device)
    }

    /// 选 1080P 且帧率最高的采集格式，避免被默认压在 720P
    private func applyBestFormat(_ device: AVCaptureDevice) {
        var best: AVCaptureDevice.Format?
        var bestScore = 0
        for f in device.formats {
            let dims = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            let short = min(Int(dims.width), Int(dims.height))
            let long = max(Int(dims.width), Int(dims.height))
            guard short >= 1080 else { continue }       // 至少 1080P
            let maxFPS = f.videoSupportedFrameRateRanges.map { $0.maxFrameRate }.max() ?? 0
            let score = long * 1000 + Int(maxFPS)
            if score > bestScore {
                bestScore = score
                best = f
            }
        }
        if let f = best {
            device.activeFormat = f
            let maxFPS = f.videoSupportedFrameRateRanges.map { $0.maxFrameRate }.max() ?? 30
            let want = min(Double(fps), maxFPS)
            device.activeVideoMinFrameDuration = CMTime(value: 1, timescale: CMTimeScale(want))
            device.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: CMTimeScale(want))
        }
    }

    private func configureContinuousAutofocus() {
        guard let device = currentDevice else { return }
        do {
            try device.lockForConfiguration()
            if device.isFocusModeSupported(.continuousAutoFocus) {
                device.focusMode = .continuousAutoFocus
            }
            if device.isExposureModeSupported(.continuousAutoExposure) {
                device.exposureMode = .continuousAutoExposure
            }
            device.unlockForConfiguration()
        } catch {
            NSLog("[LivePusherPro] 连续对焦设置失败: %@", error.localizedDescription)
        }
    }

    /// 只在明显过曝时轻微压暗，避免每 3 秒抢一次设备锁
    private func startExposureGuard() {
        stopExposureGuard()
        exposureTimer = Timer.scheduledTimer(withTimeInterval: 8.0, repeats: true) { [weak self] _ in
            guard let self = self, let device = self.currentDevice else { return }
            guard device.exposureMode == .continuousAutoExposure else { return }
            do {
                try device.lockForConfiguration()
                if device.exposureTargetOffset > 1.0 {
                    let target = max(device.exposureTargetOffset * -0.3, -0.6)
                    device.setExposureTargetBias(Float(target), completionHandler: nil)
                }
                device.unlockForConfiguration()
            } catch { }
        }
    }

    private func stopExposureGuard() {
        exposureTimer?.invalidate()
        exposureTimer = nil
    }

    private func setTorchInternal(_ on: Bool) {
        guard let device = currentDevice, device.hasTorch else { return }
        do {
            try device.lockForConfiguration()
            device.torchMode = on ? .on : .off
            device.unlockForConfiguration()
        } catch { }
    }

    /// 预览层铺在 webview 最底层，nvue 的 UI 自然盖在上面
    private func installPreviewView() {
        guard let stream = stream else { return }
        if hkView != nil { return }
        let container = UIView(frame: UIScreen.main.bounds)
        container.backgroundColor = .black
        container.isUserInteractionEnabled = false

        let view = HKView(frame: container.bounds)
        view.videoGravity = .resizeAspectFill
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.attachStream(stream)
        container.addSubview(view)

        if let root = UIApplication.shared.keyWindow?.rootViewController?.view {
            container.frame = root.bounds
            root.insertSubview(container, at: 0)
        } else {
            UIApplication.shared.keyWindow?.addSubview(container)
        }
        hkView = view
        previewContainer = container
    }

    // MARK: - 工具

    static func pickDevice(position: AVCaptureDevice.Position) -> AVCaptureDevice? {
        let types: [AVCaptureDevice.DeviceType] = [
            .builtInWideAngleCamera,
            .builtInDualWideCamera,
            .builtInTripleCamera
        ]
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: types,
            mediaType: .video,
            position: position
        )
        // 优先虚拟多摄（支持 0.5x 超广角），否则退回广角
        return discovery.devices.first { $0.deviceType == .builtInTripleCamera }
            ?? discovery.devices.first { $0.deviceType == .builtInDualWideCamera }
            ?? discovery.devices.first { $0.deviceType == .builtInWideAngleCamera }
    }

    private func zoomRange(for device: AVCaptureDevice) -> (min: CGFloat, max: CGFloat, optical: CGFloat) {
        let minZ = max(device.minAvailableVideoZoomFactor, 1.0)
        let optical = device.virtualDeviceSwitchOverVideoZoomFactors
            .compactMap { $0 as? NSNumber }
            .first?.doubleValue ?? 1.0
        let cap = max(device.videoZoomFactorUpscaleThreshold, 1.0)
        return (minZ, min(cap, 3.0), CGFloat(optical))
    }

    /// rtmp://host/app/stream?txSecret=..&txTime=.. → connect: rtmp://host/app, streamName: stream?txSecret=..&txTime=..
    static func parseRTMP(_ url: String) -> (connectURL: String, streamName: String)? {
        guard url.lowercased().hasPrefix("rtmp") else { return nil }
        guard let qIndex = url.firstIndex(of: "?") else {
            let parts = url.components(separatedBy: "/")
            guard parts.count >= 5 else { return nil }
            let name = parts.last ?? ""
            let connect = parts.dropLast().joined(separator: "/")
            return (connect, name)
        }
        let base = String(url[url.startIndex..<qIndex])
        let query = String(url[url.index(after: qIndex)...])
        var parts = base.components(separatedBy: "/")
        guard parts.count >= 5 else { return nil }
        let name = parts.removeLast()
        let connect = parts.joined(separator: "/")
        return (connect, "\(name)?\(query)")
    }

    private func configureAudioSession() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .default,
                                options: [.defaultToSpeaker, .allowBluetooth])
        try session.setActive(true)
    }

    private func postState(_ value: String, _ code: Int, _ msg: String) {
        NotificationCenter.default.post(name: LPPEngine.stateNotification,
                                        object: nil,
                                        userInfo: ["value": value, "code": code, "msg": msg])
    }
}

// MARK: - RTMPStreamDelegate

extension LPPEngine: RTMPStreamDelegate {

    public func rtmpStream(_ stream: RTMPStream, didPublishInsufficientBW connection: RTMPConnection) {
        postState("weak", -100, "上行带宽不足")
    }

    public func rtmpStreamDidClear(_ stream: RTMPStream) {
        postState("disconnected", 0, "")
    }
}