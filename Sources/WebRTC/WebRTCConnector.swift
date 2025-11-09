import Core
import AVFAudio
import CoreMedia
import Foundation
@preconcurrency import LiveKitWebRTC
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// 远程音频渲染器，用于获取下行音频轨道的 PCM 数据
private final class RemoteAudioRenderer: NSObject, LKRTCAudioRenderer {
    // 数据接收统计
    private(set) var receivedFrameCount: Int = 0
    private(set) var lastReceivedTime: Date?
    private let lockQueue = DispatchQueue(label: "com.realtime.audio.renderer")
    
    func render(pcmBuffer: AVAudioPCMBuffer) {
        lockQueue.async { [weak self] in
            guard let self = self else { return }
            self.receivedFrameCount += 1
            self.lastReceivedTime = Date()
        }
//        print("[RemoteAudioRenderer] ✅ render(pcmBuffer:) 被调用 - 帧数: \(pcmBuffer.frameLength), 格式: \(pcmBuffer.format)")
        
        // 处理 PCM 数据
        processPCMBuffer(pcmBuffer)
    }
    
    private func processPCMBuffer(_ buffer: AVAudioPCMBuffer) {
        let audioFormat = buffer.format.streamDescription.pointee
        
        let frameLength = Int(buffer.frameLength)
        let channels = Int(audioFormat.mChannelsPerFrame)
        let bytesPerSample = Int(audioFormat.mBitsPerChannel / 8)
        let dataSize = frameLength * channels * bytesPerSample
        
        // 从 int16ChannelData 直接获取 Int16 格式数据
        if let channelData = buffer.int16ChannelData {
            let int16Data = channelData[0]
            let pcmData = Data(bytes: int16Data, count: dataSize)
            onAudioData?(pcmData)
        }
    }
    
	var onAudioData: ((Data) -> Void)?
	
//	func renderSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
//		// 从 CMSampleBuffer 中提取音频数据
//		guard let formatDescription = CMSampleBufferGetFormatDescription(sampleBuffer) else {
//			return
//		}
//		
//		// 获取音频格式信息
//		let audioFormatList = CMAudioFormatDescriptionGetStreamBasicDescription(formatDescription)
//		guard let audioFormat = audioFormatList?.pointee else {
//			return
//		}
//		
//		// 获取音频数据块
//		var blockBuffer: CMBlockBuffer?
//		let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
//			sampleBuffer,
//			bufferListSizeNeededOut: nil,
//			bufferListOut: nil,
//			bufferListSize: 0,
//			blockBufferAllocator: nil,
//			blockBufferMemoryAllocator: nil,
//			flags: 0,
//			blockBufferOut: &blockBuffer
//		)
//		
//		guard status == noErr, let blockBuffer = blockBuffer else {
//			return
//		}
//		
//		// 获取帧数
//		let numSamples = CMSampleBufferGetNumSamples(sampleBuffer)
//		let numChannels = Int(audioFormat.mChannelsPerFrame)
//		let bytesPerSample = Int(audioFormat.mBitsPerChannel / 8)
//		let dataSize = Int(numSamples) * numChannels * bytesPerSample
//		
//		// 分配内存并复制数据
//		var dataPointer: UnsafeMutablePointer<Int8>?
//		let blockBufferStatus = CMBlockBufferGetDataPointer(
//			blockBuffer,
//			atOffset: 0,
//			lengthAtOffsetOut: nil,
//			totalLengthOut: nil,
//			dataPointerOut: &dataPointer
//		)
//		
//		guard blockBufferStatus == noErr, let pointer = dataPointer else {
//			return
//		}
//		
//		// 创建 Data 对象
//		let audioData = Data(bytes: pointer, count: dataSize)
//		onAudioData?(audioData)
//	}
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
            
            // 创建并添加音频渲染器以获取 PCM 数据
            let renderer = RemoteAudioRenderer()
            renderer.onAudioData = { [weak self] pcmData in
//                print("  - pcmData: \(pcmData)")
                // 将 PCM 数据通过流传递出去
                self?.remoteAudioPCMContinuation.yield(pcmData)
            }
            
            audioTrack.add(renderer)
            self.remoteAudioRenderer = renderer
            self.remoteAudioTrack = audioTrack
            
            // 开始监控音频轨道状态
            startAudioTrackMonitoring(audioTrack: audioTrack, renderer: renderer)
            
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
				case .open: status = .connected
				case .closing, .closed: status = .disconnected
				default: break
			}
		}
	}
}
