//
//  LivePusherProBeauty.swift
//  LivePusherPro
//
//  采集 + 美颜 + 预览渲染。
//  - 采集：自建 AVCaptureSession + AVCaptureVideoDataOutput，拿到原始帧
//  - 美颜：CoreImage 滤镜链（磨皮 / 美白 / 红润 / 锐化），强度全部可调
//  - 输出：处理后的 CVPixelBuffer 交给 HaishinKit 编码；同一帧渲染到 MTKView 做本地预览
//
//  注意：这里不用 HaishinKit 自带的 attachCamera，因为它不给"采集后、编码前"留插槽。
//

import Foundation
import AVFoundation
import CoreImage
import UIKit
import Metal
import MetalKit
import HaishinKit

// MARK: - 美颜参数

@objcMembers
public class LPPBeautyParams: NSObject {
    /// 总开关
    public var enabled: Bool = true
    /// 磨皮 0~1（珠宝建议 0.2~0.35，超过 0.5 会吃掉纹理）
    public var smooth: Float = 0.30
    /// 美白提亮 0~1
    public var whiten: Float = 0.25
    /// 红润 0~1
    public var rosy: Float = 0.15
    /// 锐化 0~1（补偿磨皮带来的糊感）
    public var sharpen: Float = 0.45

    public func dictionary() -> [String: Any] {
        [
            "beautyEnabled": enabled,
            "smooth": Double(smooth),
            "whiten": Double(whiten),
            "rosy": Double(rosy),
            "sharpen": Double(sharpen)
        ]
    }
}

// MARK: - 美颜管线

final class LPPBeautyPipeline {

    let params = LPPBeautyParams()

    private let ciContext: CIContext
    private let colorSpace = CGColorSpaceCreateDeviceRGB()
    private var pool: CVPixelBufferPool?
    private var poolWidth = 0
    private var poolHeight = 0

    init() {
        if let device = MTLCreateSystemDefaultDevice() {
            ciContext = CIContext(mtlDevice: device, options: [.cacheIntermediates: false])
        } else {
            ciContext = CIContext(options: [.useSoftwareRenderer: false])
        }
    }

    /// 采集帧 → 处理后的 BGRA pixelBuffer（用于推流与预览）
    func process(_ source: CVPixelBuffer) -> (buffer: CVPixelBuffer, image: CIImage)? {
        let input = CIImage(cvPixelBuffer: source)
        let extent = input.extent
        let width = Int(extent.width)
        let height = Int(extent.height)
        guard width > 0, height > 0 else { return nil }

        if pool == nil || poolWidth != width || poolHeight != height {
            makePool(width: width, height: height)
        }
        guard let pool = pool else { return nil }

        var destination: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &destination) == kCVReturnSuccess,
              let dst = destination else { return nil }

        let output = beauty(input).cropped(to: extent)
        ciContext.render(output, to: dst, bounds: extent, colorSpace: colorSpace)
        return (dst, output)
    }

    // MARK: 滤镜链

    private func beauty(_ input: CIImage) -> CIImage {
        guard params.enabled else { return input }
        let extent = input.extent
        var image = input

        // 1) 磨皮：高斯模糊后按 alpha 叠回原图（等价于按强度线性混合）
        if params.smooth > 0.01 {
            let sigma = Double(3.0 + 7.0 * params.smooth)
            let blurred = image.clampedToExtent()
                .applyingGaussianBlur(sigma: sigma)
                .cropped(to: extent)
            let weight = CGFloat(min(max(params.smooth, 0), 1))
            let layered = blurred.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: 1, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: 1, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: 1, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: weight)
            ])
            image = layered.composited(over: image)
        }

        // 2) 美白：提亮 + 轻微降饱和（肤色更干净，翡翠不至于发灰）
        if params.whiten > 0.01 {
            let w = CGFloat(params.whiten)
            image = image.applyingFilter("CIColorControls", parameters: [
                kCIInputBrightnessKey: 0.10 * w,
                kCIInputSaturationKey: -0.06 * w,
                kCIInputContrastKey: -0.02 * w
            ])
            image = image.applyingFilter("CIExposureAdjust", parameters: [
                kCIInputEVKey: 0.32 * w
            ])
        }

        // 3) 红润：抬一点红通道，肤色不死白
        if params.rosy > 0.01 {
            let r = CGFloat(params.rosy)
            image = image.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: 1 + 0.06 * r, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: 1 + 0.01 * r, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: 1 - 0.02 * r, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                "inputBiasVector": CIVector(x: 0.020 * r, y: 0.004 * r, z: 0.0, w: 0)
            ])
        }

        // 4) 锐化：找回磨皮丢掉的细节（珠宝靠这个"透"）
        if params.sharpen > 0.01 {
            image = image.applyingFilter("CISharpenLuminance", parameters: [
                kCIInputSharpnessKey: 1.2 * CGFloat(params.sharpen)
            ])
        }

        return image.cropped(to: extent)
    }

    private func makePool(width: Int, height: Int) {
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        var newPool: CVPixelBufferPool?
        let status = CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &newPool)
        if status == kCVReturnSuccess {
            pool = newPool
            poolWidth = width
            poolHeight = height
        }
    }
}

// MARK: - 预览视图（Metal）

final class LPPPreviewView: MTKView {

    private var commandQueue: MTLCommandQueue?
    private let renderContext: CIContext
    private let colorSpace = CGColorSpaceCreateDeviceRGB()

    override init(frame: CGRect, device: MTLDevice?) {
        let mtl = device ?? MTLCreateSystemDefaultDevice()
        if let mtl = mtl {
            renderContext = CIContext(mtlDevice: mtl, options: [.cacheIntermediates: false])
        } else {
            renderContext = CIContext(options: [.useSoftwareRenderer: false])
        }
        super.init(frame: frame, device: mtl)
        commandQueue = mtl?.makeCommandQueue()
        colorPixelFormat = .bgra8Unorm
        framebufferOnly = false
        isPaused = true
        enableSetNeedsDisplay = false
        autoResizeDrawable = true
        isUserInteractionEnabled = false
        backgroundColor = .black
    }

    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// 把处理后的画面画到 drawable 上（aspectFill，不裁切画面主体）
    func render(_ image: CIImage) {
        guard let drawable = currentDrawable,
              let passDescriptor = currentRenderPassDescriptor,
              let queue = commandQueue,
              let commandBuffer = queue.makeCommandBuffer() else { return }

        let size = CGSize(width: drawable.texture.width, height: drawable.texture.height)
        let filled = image.aspectFill(size: size)
        let bounds = CGRect(origin: .zero, size: size)

        passDescriptor.colorAttachments[0].loadAction = .clear
        passDescriptor.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        if let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: passDescriptor) {
            encoder.endEncoding()
        }
        renderContext.render(filled, to: drawable.texture, commandBuffer: commandBuffer,
                             bounds: bounds, colorSpace: colorSpace)
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }
}

private extension CIImage {
    /// 等比放大到铺满目标尺寸，居中裁切
    func aspectFill(size: CGSize) -> CIImage {
        let extent = self.extent
        guard extent.width > 0, extent.height > 0, size.width > 0, size.height > 0 else { return self }
        let scale = max(size.width / extent.width, size.height / extent.height)
        let scaled = self.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let dx = (size.width - scaled.extent.width) / 2
        let dy = (size.height - scaled.extent.height) / 2
        return scaled.transformed(by: CGAffineTransform(translationX: dx - scaled.extent.origin.x,
                                                       y: dy - scaled.extent.origin.y))
    }
}

// MARK: - 采集

final class LPPCapture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {

    let session = AVCaptureSession()

    private let captureQueue = DispatchQueue(label: "cc.livehub.lpp.capture")
    private var videoInput: AVCaptureDeviceInput?
    private var videoOutput: AVCaptureVideoDataOutput?
    private(set) var device: AVCaptureDevice?

    /// 每帧回调：原始 pixelBuffer + 时间戳
    var onFrame: ((CVPixelBuffer, CMTime) -> Void)?

    func attach(device: AVCaptureDevice) throws {
        session.beginConfiguration()
        defer { session.commitConfiguration() }

        if let old = videoInput {
            session.removeInput(old)
            videoInput = nil
        }
        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input) else {
            throw NSError(domain: "LPP", code: -3,
                          userInfo: [NSLocalizedDescriptionKey: "采集器无法绑定该摄像头"])
        }
        session.addInput(input)
        videoInput = input
        self.device = device

        if videoOutput == nil {
            let output = AVCaptureVideoDataOutput()
            output.alwaysDiscardsLateVideoFrames = true
            output.videoSettings = [
                kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)
            ]
            output.setSampleBufferDelegate(self, queue: captureQueue)
            if session.canAddOutput(output) {
                session.addOutput(output)
            }
            videoOutput = output
        }

        session.sessionPreset = .inputPriority

        if let connection = videoOutput?.connection(with: .video) {
            if #available(iOS 17.0, *) {
                if connection.isVideoRotationAngleSupported(90) {
                    connection.videoRotationAngle = 90
                }
            } else {
                connection.videoOrientation = .portrait
            }
            connection.isVideoMirrored = false
        }
    }

    func start() {
        captureQueue.async { [weak self] in
            guard let self = self else { return }
            if !self.session.isRunning {
                self.session.startRunning()
            }
        }
    }

    func stop() {
        captureQueue.async { [weak self] in
            guard let self = self else { return }
            if self.session.isRunning {
                self.session.stopRunning()
            }
        }
    }

    func captureOutput(_ output: AVCaptureOutput,
                       didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        onFrame?(pixelBuffer, pts)
    }
}