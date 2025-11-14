import Core
import AVFAudio
import AVFoundation
import CoreMedia
import Foundation
@preconcurrency import LiveKitWebRTC
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif









/// 混音器：把两路 16-bit PCM 混为一路。对长度不一致会做填 0 处理。
final class AudioMixer {
    /// 输出音量增益系数（用于放大混音后的音频）
    var outputGain: Float = 2.0 // 默认2倍增益，可调整
    
    /// 混音（16-bit little endian PCM）
    /// - 返回：混合后的 Data（与较大输入长度一致）
    func mix(pcmA: Data?, pcmB: Data?) -> Data {
        // 如果一方为空，返回另一方（或空）
        if pcmA == nil && pcmB == nil {
            return Data()
        }
        if pcmA == nil {
            return pcmB!
        }
        if pcmB == nil {
            return pcmA!
        }

        let a = pcmA!
        let b = pcmB!

        // 以最长为准，短的用 0 填充（静音）
        let maxByteCount = max(a.count, b.count)

        // 若尺寸未按 2 字节对齐，修整（应为 int16）
        let alignedMax = maxByteCount - (maxByteCount % 2)

        var mixed = Data(count: alignedMax)

        a.withUnsafeBytes { aPtr in
            b.withUnsafeBytes { bPtr in
                mixed.withUnsafeMutableBytes { outPtr in
                    let a16 = aPtr.bindMemory(to: Int16.self)
                    let b16 = bPtr.bindMemory(to: Int16.self)
                    let o16 = outPtr.bindMemory(to: Int16.self)

                    let countMax = alignedMax / 2

                    for i in 0..<countMax {
                        let aval: Int
                        if i < a16.count { aval = Int(a16[i]) } else { aval = 0 }
                        let bval: Int
                        if i < b16.count { bval = Int(b16[i]) } else { bval = 0 }

                        // 求和并 clamp 到 int16 范围
                        let sum = aval + bval
                        let clamped = sum > 32767 ? 32767 : (sum < -32768 ? -32768 : sum)
                        o16[i] = Int16(clamped)
                    }
                }
            }
        }

        return mixed
    }
}


final class PCMWriter {
    private var fileHandle: FileHandle?
    private var dataSize: UInt32 = 0
    private let path: String
    private let sampleRate: UInt32
    private let channels: UInt16

    init(path: String, sampleRate: Double, channels: AVAudioChannelCount) {
        self.path = path
        self.sampleRate = UInt32(sampleRate)
        self.channels = UInt16(channels)
    }

    func start() {
        FileManager.default.createFile(atPath: path, contents: nil)
        fileHandle = try? FileHandle(forWritingTo: URL(fileURLWithPath: path))
        
        // 记录WAV文件头参数
        let byteRate = sampleRate * UInt32(channels) * 2
        let blockAlign = channels * 2
        print("""
        [PCMWriter] 📝 WAV文件头参数（初始化）
          - 文件路径: \(path)
          - 采样率: \(sampleRate) Hz
          - 声道数: \(channels)
          - 位深度: 16 bit
          - 字节率: \(byteRate) 字节/秒
          - 块对齐: \(blockAlign) 字节
          - FileHandle创建: \(fileHandle != nil ? "成功" : "失败")
        """)
        
        writeWAVHeader()
    }

    func write(pcm: Data) {
        fileHandle?.write(pcm)
        dataSize += UInt32(pcm.count)
        
        // 记录首次写入的参数
        if dataSize == UInt32(pcm.count) {
            print("""
            [PCMWriter] ✍️ 首次写入PCM数据
              - 写入大小: \(pcm.count) 字节 (\(pcm.count / 2) 样本)
              - 累计大小: \(dataSize) 字节
            """)
        }
    }

    func stop() {
        guard let fh = fileHandle else { return }

        /// 更新文件头中的大小信息
        let riffSize = dataSize + 36
        fh.seek(toFileOffset: 4)
        fh.write(withUnsafeBytes(of: riffSize.littleEndian) { Data($0) })

        fh.seek(toFileOffset: 40)
        fh.write(withUnsafeBytes(of: dataSize.littleEndian) { Data($0) })

        // 记录文件头更新后的完整参数
        let byteRate = sampleRate * UInt32(channels) * 2
        let blockAlign = channels * 2
        let fileDuration = Double(dataSize / 2) / Double(sampleRate)
        
        print("""
        [PCMWriter] 🛑 WAV文件头参数（最终）
          - 文件路径: \(path)
          - 采样率: \(sampleRate) Hz
          - 声道数: \(channels)
          - 位深度: 16 bit
          - 字节率: \(byteRate) 字节/秒
          - 块对齐: \(blockAlign) 字节
          - 数据大小: \(dataSize) 字节 (\(dataSize / 2) 样本)
          - RIFF大小: \(riffSize) 字节
          - 文件时长: \(String(format: "%.2f", fileDuration)) 秒
        """)

        try? fh.close()
    }

    private func writeWAVHeader() {
        let byteRate = sampleRate * UInt32(channels) * 2
        let blockAlign = channels * 2

        var header = Data()
        
        header.append("RIFF".data(using: .ascii)!)
        header.append(withUnsafeBytes(of: UInt32(0).littleEndian) { Data($0) }) // placeholder
        header.append("WAVEfmt ".data(using: .ascii)!)
        header.append(withUnsafeBytes(of: UInt32(16).littleEndian) { Data($0) })
        header.append(withUnsafeBytes(of: UInt16(1).littleEndian) { Data($0) })
        header.append(withUnsafeBytes(of: channels.littleEndian) { Data($0) })
        header.append(withUnsafeBytes(of: sampleRate.littleEndian) { Data($0) })
        header.append(withUnsafeBytes(of: byteRate.littleEndian) { Data($0) })
        header.append(withUnsafeBytes(of: UInt16(blockAlign).littleEndian) { Data($0) })
        header.append(withUnsafeBytes(of: UInt16(16).littleEndian) { Data($0) })
        header.append("data".data(using: .ascii)!)
        header.append(withUnsafeBytes(of: UInt32(0).littleEndian) { Data($0) })

        fileHandle?.write(header)
    }
}

/// 远程音频渲染器，用于获取下行音频轨道的 PCM 数据
private final class RemoteAudioRenderer: NSObject, LKRTCAudioRenderer {
    // 数据接收统计
    private(set) var receivedFrameCount: Int = 0
    private(set) var lastReceivedTime: Date?
    private let lockQueue = DispatchQueue(label: "com.realtime.audio.renderer")
    
    var onAudioData: ((Data) -> Void)?
    var writer: PCMWriter?

    init(writer: PCMWriter?) {
        self.writer = writer
    }

    func setWriter(_ writer: PCMWriter?) {
        self.writer = writer
    }
    
    func render(pcmBuffer: AVAudioPCMBuffer) {
        // 处理 PCM 数据
        processPCMBuffer(pcmBuffer)
    }
    
    private func processPCMBuffer(_ buffer: AVAudioPCMBuffer) {
        let timestamp = Date()
        let audioFormat = buffer.format.streamDescription.pointee
        
        let frameLength = Int(buffer.frameLength)
        let channels = Int(audioFormat.mChannelsPerFrame)
        let bytesPerSample = Int(audioFormat.mBitsPerChannel / 8)
        let sampleRate = audioFormat.mSampleRate
        let bitsPerChannel = Int(audioFormat.mBitsPerChannel)
        let dataSize = frameLength * channels * bytesPerSample
        let isInterleaved = audioFormat.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0
        let isBigEndian = audioFormat.mFormatFlags & kAudioFormatFlagIsBigEndian != 0
        
        // 记录下行音频参数（仅在首次或参数变化时记录）
        if receivedFrameCount == 0 {
            print("""
            [RemoteAudio] 📥 下行音频PCM参数（首次接收）
              - 采样率: \(String(format: "%.0f", sampleRate)) Hz
              - 声道数: \(channels)
              - 位深度: \(bitsPerChannel) bit
              - 帧数: \(frameLength)
              - 数据大小: \(dataSize) 字节 (\(dataSize / 2) 样本)
              - 字节序: \(isBigEndian ? "Big-Endian" : "Little-Endian")
              - 交错格式: \(isInterleaved ? "是" : "否")
              - 音频格式: \(buffer.format)
            """)
        }
        
        lockQueue.async { [weak self] in
            guard let self = self else { return }
            self.receivedFrameCount += 1
            self.lastReceivedTime = timestamp
        }
        
        // 从 int16ChannelData 直接获取 Int16 格式数据
        if let channelData = buffer.int16ChannelData {
            let int16Data = channelData[0]
            let pcmData = Data(bytes: int16Data, count: dataSize)
            
            // ✅ 录音写入
            writer?.write(pcm: pcmData)
            onAudioData?(pcmData)
        } else {
            print("[RemoteAudioRenderer] ⚠️ 无法获取 int16ChannelData")
        }
    }

}

@Observable public final class WebRTCConnector: NSObject, Connector, Sendable {
	public enum WebRTCError: Error {
		case invalidEphemeralKey
		case missingAudioPermission
		case failedToCreateDataChannel
		case failedToCreatePeerConnection
		case badServerResponse(URLResponse)
		case failedToCreateSDPOffer(Swift.Error)
		case failedToSetLocalDescription(Swift.Error)
		case failedToSetRemoteDescription(Swift.Error)
	}

	public let events: AsyncThrowingStream<ServerEvent, Error>
	@MainActor public private(set) var status = RealtimeAPI.Status.disconnected

	public var isMuted: Bool {
		!audioTrack.isEnabled
	}

	package let audioTrack: LKRTCAudioTrack
	private let dataChannel: LKRTCDataChannel
	private let connection: LKRTCPeerConnection
    nonisolated(unsafe)private var remoteAudioRenderer: RemoteAudioRenderer?
    nonisolated(unsafe)private var remoteAudioTrack: LKRTCAudioTrack?
    nonisolated(unsafe)private var audioTrackMonitorTimer: Timer?

	/// 远程音频 PCM 数据流
    nonisolated(unsafe)public let remoteAudioPCMData: AsyncStream<Data>
    nonisolated(unsafe)private let remoteAudioPCMContinuation: AsyncStream<Data>.Continuation
    
    // 录完整通话需要的字段
    nonisolated(unsafe)private var mixer = AudioMixer()
    
    /// 混音输出音量增益（用于放大最终WAV文件的音量）
    /// 默认值2.0，建议范围0.5-5.0
    nonisolated(unsafe)public var mixedAudioOutputGain: Float = 2.0 {
        didSet {
            // 限制增益范围，避免过大导致削波
            mixedAudioOutputGain = max(0.1, min(5.0, mixedAudioOutputGain))
            mixer.outputGain = mixedAudioOutputGain
        }
    }

    nonisolated(unsafe)private var writerForFullCall: PCMWriter?
    nonisolated(unsafe)private var localAudioEngine: AVAudioEngine?
    
    // 时间戳追踪（用于调试）
    nonisolated(unsafe)private var lastLocalTimestamp: Date?
    nonisolated(unsafe)private var lastRemoteTimestamp: Date?
    nonisolated(unsafe)private var localCaptureCount: Int = 0
    nonisolated(unsafe)private var remoteReceiveCount: Int = 0
    nonisolated(unsafe)private var mixCount: Int = 0
    nonisolated(unsafe)private var localSampleRate: Double = 0
    nonisolated(unsafe)private var localChannels: Int = 0
    nonisolated(unsafe)private var localBufferSize: Int = 0
    nonisolated(unsafe)private var recordFilePath: String = ""
    
    // 音频块结构：包含数据和开始时间戳
    private struct AudioChunk {
        let data: Data
        let startTime: Date
        let duration: TimeInterval // 音频时长（秒）
    }
    
    // 缓冲队列：用于时间戳对齐混音
    nonisolated(unsafe)private var localAudioQueue: [AudioChunk] = []
    nonisolated(unsafe)private var remoteAudioQueue: [AudioChunk] = []
    nonisolated(unsafe)private let maxQueueSize = 100 // 最大队列长度，防止内存溢出
    nonisolated(unsafe)private let alignmentTolerance: TimeInterval = 0.05 // 50ms对齐容差

    /// 用于保证混音与写文件的顺序，避免并发写冲突
    private let mixQueue = DispatchQueue(label: "com.realtime.audio.mixQueue")

	private let stream: AsyncThrowingStream<ServerEvent, Error>.Continuation

	private static let factory: LKRTCPeerConnectionFactory = {
		LKRTCInitializeSSL()

		return LKRTCPeerConnectionFactory()
	}()

	private let encoder: JSONEncoder = {
		let encoder = JSONEncoder()
		encoder.keyEncodingStrategy = .convertToSnakeCase
		return encoder
	}()

	private let decoder: JSONDecoder = {
		let decoder = JSONDecoder()
		decoder.keyDecodingStrategy = .convertFromSnakeCase
		return decoder
	}()

	private init(connection: LKRTCPeerConnection, audioTrack: LKRTCAudioTrack, dataChannel: LKRTCDataChannel) {
		self.connection = connection
		self.audioTrack = audioTrack
		self.dataChannel = dataChannel
		(events, stream) = AsyncThrowingStream.makeStream(of: ServerEvent.self)
		(remoteAudioPCMData, remoteAudioPCMContinuation) = AsyncStream.makeStream(of: Data.self)

		super.init()

		connection.delegate = self
		dataChannel.delegate = self
	}

	deinit {
		disconnect()
	}

	package func connect(using request: URLRequest) async throws {
		guard connection.connectionState == .new else { return }

		guard AVAudioApplication.shared.recordPermission == .granted else {
			throw WebRTCError.missingAudioPermission
		}

		try await performHandshake(using: request)
		Self.configureAudioSession()
	}

	public func send(event: ClientEvent) throws {
		try dataChannel.sendData(LKRTCDataBuffer(data: encoder.encode(event), isBinary: false))
	}

	public func disconnect() {
		stopAudioTrackMonitoring()
		connection.close()
		stream.finish()
		remoteAudioPCMContinuation.finish()
		remoteAudioRenderer = nil
		remoteAudioTrack = nil
	}

	public func toggleMute() {
		audioTrack.isEnabled.toggle()
	}
}

extension WebRTCConnector {
	public static func create(connectingTo request: URLRequest) async throws -> WebRTCConnector {
		let connector = try create()
		try await connector.connect(using: request)
		return connector
	}

	package static func create() throws -> WebRTCConnector {
		guard let connection = factory.peerConnection(
			with: LKRTCConfiguration(),
			constraints: LKRTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil),
			delegate: nil
		) else { throw WebRTCError.failedToCreatePeerConnection }

		let audioTrack = Self.setupLocalAudio(for: connection)

		guard let dataChannel = connection.dataChannel(forLabel: "oai-events", configuration: LKRTCDataChannelConfiguration()) else {
			throw WebRTCError.failedToCreateDataChannel
		}

		return self.init(connection: connection, audioTrack: audioTrack, dataChannel: dataChannel)
	}
}

private extension WebRTCConnector {
	static func setupLocalAudio(for connection: LKRTCPeerConnection) -> LKRTCAudioTrack {
		let audioSource = factory.audioSource(with: LKRTCMediaConstraints(
			mandatoryConstraints: [
				"googNoiseSuppression": "true", "googHighpassFilter": "true",
				"googEchoCancellation": "true", "googAutoGainControl": "true",
			],
			optionalConstraints: nil
		))

		return tap(factory.audioTrack(with: audioSource, trackId: "local_audio")) { audioTrack in
			connection.add(audioTrack, streamIds: ["local_stream"])
		}
	}

	static func configureAudioSession() {
		#if !os(macOS)
		do {
			let audioSession = AVAudioSession.sharedInstance()
			#if os(tvOS)
			try audioSession.setCategory(.playAndRecord, options: [])
			#else
			try audioSession.setCategory(.playAndRecord, options: [.defaultToSpeaker])
			#endif
			try audioSession.setMode(.videoChat)
			try audioSession.setActive(true, options: .notifyOthersOnDeactivation)
		} catch {
			print("Failed to configure AVAudioSession: \(error)")
		}
		#endif
	}

	func performHandshake(using request: URLRequest) async throws {
		let sdp = try await Result { try await connection.offer(for: LKRTCMediaConstraints(mandatoryConstraints: ["levelControl": "true"], optionalConstraints: nil)) }
			.mapError(WebRTCError.failedToCreateSDPOffer)
			.get()

		do { try await connection.setLocalDescription(sdp) }
		catch { throw WebRTCError.failedToSetLocalDescription(error) }

		let remoteSdp = try await fetchRemoteSDP(using: request, localSdp: connection.localDescription!.sdp)

		do { try await connection.setRemoteDescription(LKRTCSessionDescription(type: .answer, sdp: remoteSdp)) }
		catch { throw WebRTCError.failedToSetRemoteDescription(error) }
	}

	private func fetchRemoteSDP(using request: URLRequest, localSdp: String) async throws -> String {
		var request = request
		request.httpBody = localSdp.data(using: .utf8)
		request.setValue("application/sdp", forHTTPHeaderField: "Content-Type")

		let (data, response) = try await URLSession.shared.data(for: request)

		guard let response = response as? HTTPURLResponse, response.statusCode == 201, let remoteSdp = String(data: data, encoding: .utf8) else {
			if (response as? HTTPURLResponse)?.statusCode == 401 { throw WebRTCError.invalidEphemeralKey }
			throw WebRTCError.badServerResponse(response)
		}

		return remoteSdp
	}
	
	// MARK: - 音频轨道状态监控
	
	/// 检查音频轨道是否正在有效使用
	func checkAudioTrackStatus() -> AudioTrackStatus {
		guard let audioTrack = remoteAudioTrack, let renderer = remoteAudioRenderer else {
			return AudioTrackStatus(
				isValid: false,
				reason: "音频轨道或渲染器不存在"
			)
		}
		
		var status = AudioTrackStatus()
		
		// 1. 检查轨道基本状态
		status.trackId = audioTrack.trackId
		status.isEnabled = audioTrack.isEnabled
        status.readyState = Int32(audioTrack.readyState.rawValue)
		
		// 2. 检查连接状态
        status.connectionState = Int32(connection.connectionState.rawValue)
        status.iceConnectionState = Int32(connection.iceConnectionState.rawValue)
		
		// 3. 检查数据接收情况
		status.receivedFrameCount = renderer.receivedFrameCount
		status.lastReceivedTime = renderer.lastReceivedTime
		
		if let lastTime = renderer.lastReceivedTime {
			let timeSinceLastFrame = Date().timeIntervalSince(lastTime)
			status.secondsSinceLastFrame = timeSinceLastFrame
			
			// 如果超过 2 秒没有收到数据，认为可能有问题
			if timeSinceLastFrame > 2.0 {
				status.isReceivingData = false
				status.reason = "超过 2 秒未收到音频数据"
			} else {
				status.isReceivingData = true
			}
		} else {
			status.isReceivingData = false
			status.reason = "从未收到过音频数据"
		}
		
		// 4. 综合判断
		status.isValid = status.isEnabled 
			&& status.readyState == 0 // .live
			&& (status.connectionState == 2 || status.connectionState == 3) // .connected 或 .connecting
			&& status.isReceivingData
		
		if !status.isValid && status.reason == nil {
			if !status.isEnabled {
				status.reason = "音频轨道未启用"
			} else if status.readyState != 0 {
				status.reason = "音频轨道状态异常 (readyState: \(status.readyState))"
			} else if status.connectionState != 2 && status.connectionState != 3 {
				status.reason = "连接状态异常 (connectionState: \(status.connectionState))"
			}
		}
		
		return status
	}
	
	/// 开始监控音频轨道状态
	private func startAudioTrackMonitoring(audioTrack: LKRTCAudioTrack, renderer: RemoteAudioRenderer) {
		stopAudioTrackMonitoring()
		
		// 每 2 秒检查一次状态（在主线程运行）
		DispatchQueue.main.async { [weak self] in
			guard let self = self else { return }
			self.audioTrackMonitorTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
				guard let self = self else { return }
				let status = self.checkAudioTrackStatus()
				self.logAudioTrackStatus(status)
			}
			// 确保 Timer 在 RunLoop 中运行
			RunLoop.current.add(self.audioTrackMonitorTimer!, forMode: .common)
		}
	}
	
	/// 停止监控音频轨道状态
	private func stopAudioTrackMonitoring() {
		audioTrackMonitorTimer?.invalidate()
		audioTrackMonitorTimer = nil
	}
	
	/// 打印音频轨道状态日志
	private func logAudioTrackStatus(_ status: AudioTrackStatus) {
		print("""
		[WebRTCConnector] 📊 [音频轨道状态检查]
		  - 轨道ID: \(status.trackId ?? "未知")
		  - 是否有效: \(status.isValid ? "✅" : "❌")
		  - 是否启用: \(status.isEnabled ? "✅" : "❌")
		  - ReadyState: \(status.readyState)
		  - 连接状态: \(status.connectionState)
		  - ICE 连接状态: \(status.iceConnectionState)
		  - 是否接收数据: \(status.isReceivingData ? "✅" : "❌")
		  - 接收帧数: \(status.receivedFrameCount)
		  - 距离上次接收: \(String(format: "%.2f", status.secondsSinceLastFrame ?? 0))秒
		  - 原因: \(status.reason ?? "正常")
		""")
	}
    
    func startRecordingRemoteAudio() {
        guard let track = remoteAudioTrack else { return }
        
        let file = NSHomeDirectory() + "/Documents/remote_ai_\(Date().timeIntervalSince1970).wav"

        let writer = PCMWriter(
            path: file,
            sampleRate: 48000,      // WebRTC 默认
            channels: 1             // 通话是单声道
        )
        writer.start()

        remoteAudioRenderer = RemoteAudioRenderer(writer: writer)

        track.add(remoteAudioRenderer!)
        
        // 开始监控音频轨道状态
        startAudioTrackMonitoring(audioTrack: audioTrack, renderer: remoteAudioRenderer!)
        print("✅ 远端录音开始, 保存到: \(file)")
    }
    
    func stopRecordingRemoteAudio() {
        remoteAudioTrack?.remove(remoteAudioRenderer!)
        remoteAudioRenderer?.writer?.stop()

        print("✅ 远端录音已停止")
    }
    
    func startFullCallRecording() {
        print("""
        [FullCallRecording] 🎙️ 开始完整通话录制
          - 录制模式: 本地麦克风 + 远程音频混音
        """)
        
        // 重置统计信息和队列
        localCaptureCount = 0
        remoteReceiveCount = 0
        mixCount = 0
        lastLocalTimestamp = nil
        lastRemoteTimestamp = nil
        localAudioQueue.removeAll()
        remoteAudioQueue.removeAll()
        
        // 准备 writer
        let file = NSHomeDirectory() + "/Documents/full_call_\(Date().timeIntervalSince1970).wav"
        recordFilePath = file
        
        print("""
        [FullCallRecording] 📝 初始化WAV文件写入器
          - 文件路径: \(file)
          - 目标采样率: 48000 Hz
          - 目标声道数: 1 (单声道)
          - 目标位深度: 16 bit
        """)
        
        let writer = PCMWriter(path: file, sampleRate: 48000, channels: 1)
        writer.start()
        self.writerForFullCall = writer
        
        // 设置混音器的输出增益
        mixer.outputGain = mixedAudioOutputGain

        // 本地 track（上行）
        startCaptureLocalPCM()

        // Remote renderer（若已有 remoteAudioRenderer, 复用；否则创建）
        if remoteAudioRenderer == nil {
            remoteAudioRenderer = RemoteAudioRenderer(writer: nil) // writer 留空，混音写入统一 writer
        }
        remoteAudioRenderer?.onAudioData = { [weak self] pcm in
            guard let self = self else { return }
            let timestamp = Date()
            self.mixQueue.async {
                self.lastRemoteTimestamp = timestamp
                self.remoteReceiveCount += 1
                
                // 计算远程音频时长（10ms，480帧，48000Hz）
                let remoteSampleRate = 48000.0
                let remoteDuration = Double(pcm.count / 2) / remoteSampleRate // 样本数 / 采样率
                
                // 创建远程音频块并加入队列
                let remoteChunk = AudioChunk(data: pcm, startTime: timestamp, duration: remoteDuration)
                self.remoteAudioQueue.append(remoteChunk)
                
                // 尝试进行对齐混音
                self.mixAndWriteIfNeeded()
            }
        }

        // attach remote renderer if track exists
        if let rTrack = remoteAudioTrack, let rRenderer = remoteAudioRenderer {
            rTrack.add(rRenderer)
        }
    }

    func stopFullCallRecording() {
        mixQueue.sync { } // 等待队列清空所有待处理的混音任务

        // detach renderers
        if let rTrack = remoteAudioTrack, let rRenderer = remoteAudioRenderer {
            rTrack.remove(rRenderer)
        }

        // flush & close writer
        writerForFullCall?.stop()
        writerForFullCall = nil

        localAudioEngine?.stop()
        
        // 清理缓存和队列
        localAudioQueue.removeAll()
        remoteAudioQueue.removeAll()
        lastLocalTimestamp = nil
        lastRemoteTimestamp = nil
        // 注意：不要把 remoteAudioRenderer 置 nil（如果仍想单独使用远端录音），可按需求修改
        
        // 检查WAV文件并读取实际参数
        let filePath = recordFilePath
        let fileURL = URL(fileURLWithPath: filePath)
        
        print("""
        [WAVFile] 📄 检查WAV文件
          - 文件路径: \(filePath)
          - URL创建方式: URL(fileURLWithPath:) ✅
        """)
        
        // 检查文件是否存在
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: filePath) {
            if let attributes = try? fileManager.attributesOfItem(atPath: filePath) {
                let fileSize = attributes[.size] as? Int64 ?? 0
                print("""
                [WAVFile] ✅ 文件存在
                  - 文件大小: \(fileSize) 字节
                """)
            }
        } else {
            print("""
            [WAVFile] ❌ 文件不存在: \(filePath)
            """)
        }
        
        // 使用AVFoundation读取WAV文件的实际参数
        let asset = AVURLAsset(url: fileURL)
        var actualSampleRate: Double = 0
        var actualChannels: Int = 0
        var actualBitsPerChannel: Int = 0
        var actualDuration: TimeInterval = 0
        
        if let audioTrack = asset.tracks(withMediaType: .audio).first {
            let formatDescriptions = audioTrack.formatDescriptions
            if let formatDescription = formatDescriptions.first {
                let audioFormatDescription = formatDescription as! CMAudioFormatDescription
                if let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(audioFormatDescription) {
                    actualSampleRate = asbd.pointee.mSampleRate
                    actualChannels = Int(asbd.pointee.mChannelsPerFrame)
                    actualBitsPerChannel = Int(asbd.pointee.mBitsPerChannel)
                }
            }
            actualDuration = CMTimeGetSeconds(audioTrack.timeRange.duration)
        }
        
        // 记录实际WAV文件参数
        print("""
        [WAVFile] 📊 实际WAV文件参数（从AVFoundation读取）
          - 采样率: \(String(format: "%.0f", actualSampleRate)) Hz
          - 声道数: \(actualChannels)
          - 位深度: \(actualBitsPerChannel) bit
          - 文件时长: \(String(format: "%.2f", actualDuration)) 秒
        """)
        
        // 参数对比
        let expectedSampleRate = 48000.0
        let expectedChannels = 1
        let expectedBitsPerChannel = 16
        
        let sampleRateMatch = abs(actualSampleRate - expectedSampleRate) < 1.0
        let channelsMatch = actualChannels == expectedChannels
        let bitsMatch = actualBitsPerChannel == expectedBitsPerChannel
        
        print("""
        [参数对比] 📋 WAV文件参数一致性检查
          - 采样率: 期望=\(String(format: "%.0f", expectedSampleRate))Hz, 实际=\(String(format: "%.0f", actualSampleRate))Hz \(sampleRateMatch ? "✅" : "❌")
          - 声道数: 期望=\(expectedChannels), 实际=\(actualChannels) \(channelsMatch ? "✅" : "❌")
          - 位深度: 期望=\(expectedBitsPerChannel)bit, 实际=\(actualBitsPerChannel)bit \(bitsMatch ? "✅" : "❌")
        """)
        
        // ✅ 开始转码为 M4A
        let m4aURL = fileURL.deletingPathExtension().appendingPathExtension("m4a")
        convertWavToM4A(wavURL: fileURL, outputURL: m4aURL) { [weak self] success in
            var userInfo: [String:URL]
            if success {
                userInfo = ["url":m4aURL]
                print("✅ 已成功转码为 M4A: \(m4aURL.path)")
                // ✅ 删除 WAV（节省空间）
                try? FileManager.default.removeItem(at: fileURL)
            } else {
                userInfo = ["url":fileURL]
                print("❌ M4A 转码失败，保留 WAV")
            }
            NotificationCenter.default.post(name: NSNotification.Name("WebRTCRecoderAudioM4A"), object: userInfo)
        }
        
    }
    
    /// 将大块音频数据拆分成小块（用于本地100ms数据拆分成10ms块）
    private func splitAudioChunk(_ chunk: AudioChunk, targetDuration: TimeInterval) -> [AudioChunk] {
        let samplesPerSecond = localSampleRate > 0 ? localSampleRate : 48000.0
        let bytesPerSample = 2 // Int16
        let targetSamples = Int(targetDuration * samplesPerSecond)
        let targetBytes = targetSamples * Int(bytesPerSample)
        
        var chunks: [AudioChunk] = []
        var offset = 0
        var currentTime = chunk.startTime
        
        while offset < chunk.data.count {
            let remainingBytes = chunk.data.count - offset
            let bytesToTake = min(targetBytes, remainingBytes)
            let actualDuration = Double(bytesToTake) / (samplesPerSecond * Double(bytesPerSample))
            
            let subData = chunk.data.subdata(in: offset..<(offset + bytesToTake))
            chunks.append(AudioChunk(data: subData, startTime: currentTime, duration: actualDuration))
            
            offset += bytesToTake
            currentTime = currentTime.addingTimeInterval(actualDuration)
        }
        
        return chunks
    }
    
    /// 按照时间戳对齐进行混音
    private func processAlignedMixing() {
        guard let writer = writerForFullCall else { return }
        
        // 限制队列大小，防止内存溢出
        if localAudioQueue.count > maxQueueSize {
            let removed = localAudioQueue.removeFirst()
            print("[MixAndWrite] ⚠️ 本地队列溢出，移除最旧数据: \(removed.data.count) 字节")
        }
        if remoteAudioQueue.count > maxQueueSize {
            let removed = remoteAudioQueue.removeFirst()
            print("[MixAndWrite] ⚠️ 远程队列溢出，移除最旧数据: \(removed.data.count) 字节")
        }
        
        // 尝试对齐混音：找到时间戳最接近的两个块
        while !localAudioQueue.isEmpty && !remoteAudioQueue.isEmpty {
            let localChunk = localAudioQueue[0]
            let remoteChunk = remoteAudioQueue[0]
            
            let timeDiff = abs(localChunk.startTime.timeIntervalSince(remoteChunk.startTime))
            
            // 如果时间差在容差范围内，进行混音
            if timeDiff <= alignmentTolerance {
                mixCount += 1
                
                // 记录首次混音时的参数对比
                if mixCount == 1 {
                    let localSamples = localChunk.data.count / 2
                    let remoteSamples = remoteChunk.data.count / 2
                    let localSampleRate = localSampleRate > 0 ? localSampleRate : 48000.0
                    let remoteSampleRate = 48000.0 // 远程音频固定为48000Hz
                    
                    print("""
                    [AudioMixer] 🔀 混音参数（首次混音）
                      - 本地音频块:
                        * 数据大小: \(localChunk.data.count) 字节 (\(localSamples) 样本)
                        * 时长: \(String(format: "%.2f", localChunk.duration * 1000.0)) ms
                        * 采样率: \(String(format: "%.0f", localSampleRate)) Hz
                        * 声道数: \(localChannels)
                      - 远程音频块:
                        * 数据大小: \(remoteChunk.data.count) 字节 (\(remoteSamples) 样本)
                        * 时长: \(String(format: "%.2f", remoteChunk.duration * 1000.0)) ms
                        * 采样率: \(String(format: "%.0f", remoteSampleRate)) Hz
                        * 声道数: 1
                      - 时间差: \(String(format: "%.2f", timeDiff * 1000.0)) ms
                    """)
                }
                
                let mixed = mixer.mix(pcmA: localChunk.data, pcmB: remoteChunk.data)
                // 对所有写入的音频应用音量放大
                let amplified = amplifyAudio(mixed, gain: mixedAudioOutputGain)
                writer.write(pcm: amplified)
                
                // 记录首次混音后的输出参数
                if mixCount == 1 {
                    print("""
                    [AudioMixer] ✅ 混音输出参数（首次混音）
                      - 输出数据大小: \(mixed.count) 字节 (\(mixed.count / 2) 样本)
                      - 输出时长: \(String(format: "%.2f", Double(mixed.count / 2) / 48000.0 * 1000.0)) ms
                    """)
                }
                
                // 移除已混音的块
                localAudioQueue.removeFirst()
                remoteAudioQueue.removeFirst()
            } else if localChunk.startTime < remoteChunk.startTime {
                // 本地数据更早，等待远程数据
                // 如果时间差太大，直接写入本地数据（避免无限等待）
                if timeDiff > 0.2 { // 200ms容差
                    mixCount += 1
                    // 对单独写入的本地音频也应用音量放大
                    let amplified = amplifyAudio(localChunk.data, gain: mixedAudioOutputGain)
                    writer.write(pcm: amplified)
                    localAudioQueue.removeFirst()
                } else {
                    break // 等待更多数据
                }
            } else {
                // 远程数据更早，等待本地数据
                // 如果时间差太大，直接写入远程数据
                if timeDiff > 0.2 { // 200ms容差
                    mixCount += 1
                    // 对单独写入的远程音频也应用音量放大
                    let amplified = amplifyAudio(remoteChunk.data, gain: mixedAudioOutputGain)
                    writer.write(pcm: amplified)
                    remoteAudioQueue.removeFirst()
                } else {
                    break // 等待更多数据
                }
            }
        }
    }
    
    private func mixAndWriteIfNeeded() {
        // 在 mixQueue 上调用
        // 新的混音逻辑：基于队列和时间戳对齐
        processAlignedMixing()
    }
    
    /// 对16-bit PCM数据进行音量放大
    /// - Parameters:
    ///   - data: 16-bit little-endian PCM数据
    ///   - gain: 增益系数（建议范围0.5-5.0）
    /// - Returns: 放大后的PCM数据
    private func amplifyAudio(_ data: Data, gain: Float) -> Data {
        guard gain != 1.0 && data.count > 0 else {
            return data
        }
        
        guard data.count % 2 == 0 else {
            // 数据长度必须是2的倍数（16-bit = 2字节）
            return data
        }
        
        var amplified = Data(count: data.count)
        
        data.withUnsafeBytes { inputPtr in
            amplified.withUnsafeMutableBytes { outputPtr in
                let input16 = inputPtr.bindMemory(to: Int16.self)
                let output16 = outputPtr.bindMemory(to: Int16.self)
                
                for i in 0..<input16.count {
                    // 转换为Float进行增益计算
                    let floatValue = Float(input16[i])
                    let amplifiedValue = floatValue * gain
                    
                    // 限制在Int16范围内，避免削波
                    let clampedValue = max(-32768.0, min(32767.0, amplifiedValue))
                    output16[i] = Int16(clampedValue)
                }
            }
        }
        
        return amplified
    }
    
    /// 将浮点PCM缓冲区转换为int16格式的Data
    /// - Parameter buffer: AVAudioPCMBuffer，包含浮点PCM数据（Float32，范围-1.0到1.0）
    /// - Returns: Data，包含int16格式的PCM数据（Int16，范围-32768到32767）
    private func convertFloatBufferToInt16(_ buffer: AVAudioPCMBuffer) -> Data {
        guard let floatChannelData = buffer.floatChannelData else {
            return Data()
        }
        
        let frameLength = Int(buffer.frameLength)
        let channels = Int(buffer.format.channelCount)
        let sampleCount = frameLength * channels
        
        // 创建Int16数组
        var int16Samples = [Int16](repeating: 0, count: sampleCount)
        
        // 转换浮点数据为int16
        for channel in 0..<channels {
            let channelData = floatChannelData[channel]
            for frame in 0..<frameLength {
                let floatValue = channelData[frame]
                // 将 -1.0 到 1.0 的范围转换为 -32768 到 32767
                let scaledValue = floatValue * 32767.0
                // 处理边界情况，确保值在Int16范围内
                let clampedValue = max(-32768.0, min(32767.0, scaledValue))
                let int16Value = Int16(clampedValue)
                
                // 如果是多声道，交错存储（L, R, L, R...）
                // 如果是单声道，直接存储
                let index = frame * channels + channel
                int16Samples[index] = int16Value
            }
        }
        
        // 将Int16数组转换为Data（little-endian字节序）
        return int16Samples.withUnsafeBytes { Data($0) }
    }
    
    func startCaptureLocalPCM() {
        let audioSession = AVAudioSession.sharedInstance()
        try? audioSession.setCategory(.playAndRecord, mode: .videoChat, options: [.defaultToSpeaker])
        try? audioSession.setActive(true)

        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.inputFormat(forBus: 0)
        
        // 记录音频格式信息
        let sampleRate = format.sampleRate
        let channels = format.channelCount
        let bufferSize = 960
        
        // 记录麦克风音频参数
        let audioFormatDesc = format.streamDescription.pointee
        let bitsPerChannel = Int(audioFormatDesc.mBitsPerChannel)
        let bytesPerSample = Int(audioFormatDesc.mBitsPerChannel / 8)
        let isInterleaved = audioFormatDesc.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0
        let isBigEndian = audioFormatDesc.mFormatFlags & kAudioFormatFlagIsBigEndian != 0
        
        print("""
        [LocalAudio] 🎤 麦克风音频PCM参数（初始化）
          - 采样率: \(String(format: "%.0f", sampleRate)) Hz
          - 声道数: \(Int(channels))
          - 位深度: \(bitsPerChannel) bit (原始Float32，转换为Int16)
          - Buffer大小: \(bufferSize) 帧
          - Buffer时长: \(String(format: "%.2f", Double(bufferSize) / sampleRate * 1000.0)) ms
          - 字节序: \(isBigEndian ? "Big-Endian" : "Little-Endian")
          - 交错格式: \(isInterleaved ? "是" : "否")
          - 音频格式: \(format)
        """)
        
        self.localSampleRate = sampleRate
        self.localChannels = Int(channels)
        self.localBufferSize = bufferSize

        input.installTap(onBus: 0, bufferSize: UInt32(bufferSize), format: format) { buffer, _ in
            let timestamp = Date()
            
            // ⚠️ 这里是浮点 PCM，需要转 int16
            let pcmData = self.convertFloatBufferToInt16(buffer)
            
            // 计算音频时长
            let frameLength = Int(buffer.frameLength)
            let audioDuration = Double(frameLength) / sampleRate
            
            // 记录首次捕获的参数
            if self.localCaptureCount == 0 {
                print("""
                [LocalAudio] 🎙️ 麦克风音频捕获参数（首次捕获）
                  - 实际帧数: \(frameLength)
                  - 转换后数据大小: \(pcmData.count) 字节 (\(pcmData.count / 2) 样本)
                  - 音频时长: \(String(format: "%.2f", audioDuration * 1000.0)) ms
                  - 实际采样率: \(String(format: "%.0f", sampleRate)) Hz
                """)
            }
            
            self.localCaptureCount += 1
            self.lastLocalTimestamp = timestamp
            
            // 将本地音频数据拆分成10ms块并加入队列
            let localChunk = AudioChunk(data: pcmData, startTime: timestamp, duration: audioDuration)
            
            // 将100ms的大块拆分成10ms的小块（与远程音频对齐）
            let targetChunkDuration: TimeInterval = 0.01 // 10ms
            let splitChunks = self.splitAudioChunk(localChunk, targetDuration: targetChunkDuration)
            
            self.mixQueue.async {
                // 将拆分后的块加入队列
                for chunk in splitChunks {
                    self.localAudioQueue.append(chunk)
                }
                
                // 尝试进行对齐混音
                self.mixAndWriteIfNeeded()
            }
        }

        try? engine.start()
        self.localAudioEngine = engine
    }
    
    func convertWavToM4A(wavURL: URL, outputURL: URL, completion: @escaping (Bool) -> Void) {
        print("""
        [WavToM4A] 🎵 开始M4A转码
          - 输入WAV URL: \(wavURL.absoluteString)
          - 输入WAV路径: \(wavURL.path)
          - 输出M4A URL: \(outputURL.absoluteString)
          - 输出M4A路径: \(outputURL.path)
        """)
        
        let asset = AVURLAsset(url: wavURL)
        
        // 读取输入WAV文件的参数
        var inputSampleRate: Double = 0
        var inputChannels: Int = 0
        var inputBitsPerChannel: Int = 0
        var inputDuration: TimeInterval = 0
        
        if let audioTrack = asset.tracks(withMediaType: .audio).first {
            let formatDescriptions = audioTrack.formatDescriptions
            if let formatDescription = formatDescriptions.first {
                let audioFormatDescription = formatDescription as! CMAudioFormatDescription
                if let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(audioFormatDescription) {
                    inputSampleRate = asbd.pointee.mSampleRate
                    inputChannels = Int(asbd.pointee.mChannelsPerFrame)
                    inputBitsPerChannel = Int(asbd.pointee.mBitsPerChannel)
                }
            }
            inputDuration = CMTimeGetSeconds(audioTrack.timeRange.duration)
        }
        
        print("""
        [WavToM4A] 📊 输入WAV文件参数
          - 采样率: \(String(format: "%.0f", inputSampleRate)) Hz
          - 声道数: \(inputChannels)
          - 位深度: \(inputBitsPerChannel) bit
          - 文件时长: \(String(format: "%.2f", inputDuration)) 秒
        """)
        
        guard let exportSession = AVAssetExportSession(asset: asset,
                                                       presetName: AVAssetExportPresetAppleM4A) else {
            print("""
            [WavToM4A] ❌ AVAssetExportSession创建失败
              - 预设: \(AVAssetExportPresetAppleM4A)
              - 可能原因: 文件格式不支持或文件损坏
            """)
            completion(false)
            return
        }

        exportSession.outputURL = outputURL
        exportSession.outputFileType = .m4a
        
        print("""
        [WavToM4A] ⚙️ 转码配置
          - 预设: \(AVAssetExportPresetAppleM4A)
          - 输出文件类型: M4A
          - 输出URL: \(outputURL.path)
        """)
        
        print("[WavToM4A] ▶️ 开始异步转码...")
        
        exportSession.exportAsynchronously {
            switch exportSession.status {
            case .completed:
                // 检查输出文件
                if FileManager.default.fileExists(atPath: outputURL.path) {
                    if let attributes = try? FileManager.default.attributesOfItem(atPath: outputURL.path) {
                        let fileSize = attributes[.size] as? Int64 ?? 0
                        print("""
                        [WavToM4A] ✅ 转码成功
                          - 输出文件路径: \(outputURL.path)
                          - 输出文件大小: \(fileSize) 字节
                        """)
                    }
                }
                completion(true)
            case .failed:
                if let error = exportSession.error {
                    let nsError = error as NSError
                    print("""
                    [WavToM4A] ❌ 转码失败
                      - 错误域: \(nsError.domain)
                      - 错误代码: \(nsError.code)
                      - 错误描述: \(nsError.localizedDescription)
                      - 失败原因: \(nsError.localizedFailureReason ?? "未知")
                      - 用户信息: \(nsError.userInfo)
                    """)
                } else {
                    print("[WavToM4A] ❌ 转码失败: 未知错误")
                }
                completion(false)
            case .cancelled:
                print("[WavToM4A] ⚠️ 转码已取消")
                completion(false)
            case .waiting:
                print("[WavToM4A] ⏳ 转码等待中...")
            case .exporting:
                print("[WavToM4A] 🔄 转码进行中... 进度: \(String(format: "%.1f", exportSession.progress * 100))%")
            case .unknown:
                print("[WavToM4A] ❓ 转码状态未知")
                completion(false)
            @unknown default:
                print("[WavToM4A] ❓ 转码状态: \(exportSession.status.rawValue)")
                completion(false)
            }
        }
    }

}

// MARK: - 音频轨道状态结构体

struct AudioTrackStatus {
	var isValid: Bool = false
	var trackId: String?
	var isEnabled: Bool = false
	var readyState: Int32 = -1
	var connectionState: Int32 = -1
	var iceConnectionState: Int32 = -1
	var isReceivingData: Bool = false
	var receivedFrameCount: Int = 0
	var lastReceivedTime: Date?
	var secondsSinceLastFrame: TimeInterval?
	var reason: String?
}

extension WebRTCConnector: LKRTCPeerConnectionDelegate {
	public func peerConnectionShouldNegotiate(_: LKRTCPeerConnection) {}
    
    public func peerConnection(_ peerConnection: LKRTCPeerConnection, didAdd rtpReceiver: LKRTCRtpReceiver, streams mediaStreams: [LKRTCMediaStream]) {
        print("[WebRTCConnector] 🔍 [远程音频轨道] 开始获取远程音频轨道")
        print("  - RTP Receiver track 类型: \(type(of: rtpReceiver.track))")
        print("  - 媒体流数量: \(mediaStreams.count)")
        print("  - peerConnection: \(peerConnection) - rtpReceiver: \(rtpReceiver) - mediaStreams:\(mediaStreams)")
        
        // 新版本 API：从 RTP Receiver 直接获取音频轨道（推荐方式）
        if let audioTrack = rtpReceiver.track as? LKRTCAudioTrack {
            print("[WebRTCConnector] ✅ [远程音频轨道] 从 RTP Receiver 获取远程音频轨道成功")
            print("  - 轨道ID: \(audioTrack.trackId)")
            print("  - 是否启用: \(audioTrack.isEnabled)")
            print("  - 状态: \(audioTrack.readyState.rawValue)")
            
//            // 创建并添加音频渲染器以获取 PCM 数据
//            let renderer = RemoteAudioRenderer(writer: PCMWriter(path: <#String#>, sampleRate: <#Double#>, channels: <#AVAudioChannelCount#>))
//            renderer.onAudioData = { [weak self] pcmData in
////                print("  - pcmData: \(pcmData)")
//                // 将 PCM 数据通过流传递出去
//                self?.remoteAudioPCMContinuation.yield(pcmData)
//            }
//            
//            audioTrack.add(renderer)
//            self.remoteAudioRenderer = renderer
            self.remoteAudioTrack = audioTrack
            

            
            print("[WebRTCConnector] ✅ [远程音频轨道] 已添加音频渲染器，开始接收 PCM 数据")
            
            return
        } else {
            print("[WebRTCConnector] 别的轨道：\(rtpReceiver.track) - \(type(of: rtpReceiver.track))")
        }
        
        print("[WebRTCConnector] ⚠️ [远程音频轨道] 未能获取到音频轨道")
    }
    
	public func peerConnection(_: LKRTCPeerConnection, didAdd _: LKRTCMediaStream) {}
	public func peerConnection(_: LKRTCPeerConnection, didOpen _: LKRTCDataChannel) {}
	public func peerConnection(_: LKRTCPeerConnection, didRemove _: LKRTCMediaStream) {}
	public func peerConnection(_: LKRTCPeerConnection, didChange _: LKRTCSignalingState) {}
	public func peerConnection(_: LKRTCPeerConnection, didGenerate _: LKRTCIceCandidate) {}
	public func peerConnection(_: LKRTCPeerConnection, didRemove _: [LKRTCIceCandidate]) {}
	public func peerConnection(_: LKRTCPeerConnection, didChange _: LKRTCIceGatheringState) {}

	public func peerConnection(_: LKRTCPeerConnection, didChange newState: LKRTCIceConnectionState) {
		print("ICE Connection State changed to: \(newState)")
        if newState == .connected {
            //延时2s 调用 startRecordingRemoteAudio()
            DispatchQueue.main.asyncAfter(deadline: DispatchTime.now() + 2, execute: { [weak self] in
                self?.startFullCallRecording()
            })
        } else if newState == .closed {
            DispatchQueue.main.asyncAfter(deadline: DispatchTime.now() + 2, execute: { [weak self] in
                self?.stopFullCallRecording()
            })
        }
	}
}

extension WebRTCConnector: LKRTCDataChannelDelegate {
	public func dataChannel(_: LKRTCDataChannel, didReceiveMessageWith buffer: LKRTCDataBuffer) {
		do { try stream.yield(decoder.decode(ServerEvent.self, from: buffer.data)) }
		catch {
			print("Failed to decode server event: \(String(data: buffer.data, encoding: .utf8) ?? "<invalid utf8>")")
			stream.finish(throwing: error)
		}
	}

	public func dataChannelDidChangeState(_ dataChannel: LKRTCDataChannel) {
		Task { @MainActor [state = dataChannel.readyState] in
			switch state {
				case .open: 
					status = .connected
				case .closing, .closed: status = .disconnected
				default: break
			}
		}
	}
}
