package ai.vigilis.realtimevoice

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.util.Log
import kotlinx.coroutines.suspendCancellableCoroutine
import okhttp3.OkHttpClient
import org.json.JSONObject
import org.webrtc.AudioTrack
import org.webrtc.DataChannel
import org.webrtc.IceCandidate
import org.webrtc.MediaConstraints
import org.webrtc.MediaStream
import org.webrtc.PeerConnection
import org.webrtc.PeerConnectionFactory
import org.webrtc.RtpReceiver
import org.webrtc.SdpObserver
import org.webrtc.SessionDescription
import org.webrtc.audio.JavaAudioDeviceModule
import java.nio.ByteBuffer
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException

/**
 * WebRTC peer connection to OpenAI Realtime. Port of RealtimeVoiceKit/VoiceController.swift.
 * All state lives on the main thread: WebRTC callbacks hop to it before touching anything.
 */
class VoiceController(
    context: Context,
    private val config: VoiceConfig,
    private val tokenProvider: EphemeralTokenProvider,
) {
    var listener: RealtimeVoiceListener?
        get() = engine.listener
        set(value) { engine.listener = value }

    private val appContext = context.applicationContext
    private val main = Handler(Looper.getMainLooper())
    /** No call timeout of its own: the SDP exchange is limited by [VoiceConfig.connectTimeoutMs]. */
    private val http = OkHttpClient.Builder().build()
    /** Runs the connect deadline on the main looper. */
    private val connectClock: ConnectClock = { ms, block ->
        val runnable = Runnable(block)
        main.postDelayed(runnable, ms)
        ({ main.removeCallbacks(runnable) })
    }
    /** AudioRouting was started by the connect in progress, so a failed connect stops it. */
    private var audioStartedByConnect = false
    private val audio = AudioRouting(appContext)

    private val audioDeviceModule = JavaAudioDeviceModule.builder(appContext)
        .setUseHardwareAcousticEchoCanceler(true)
        .setUseHardwareNoiseSuppressor(true)
        .createAudioDeviceModule()
    private val factory: PeerConnectionFactory

    private var peerConnection: PeerConnection? = null
    private var dataChannel: DataChannel? = null
    private var localAudioTrack: AudioTrack? = null
    /** The model's voice, muted while another app (a phone call) has the audio. */
    private var remoteAudioTrack: AudioTrack? = null
    /** A phone call (or another app) has the audio: mic and voice are off until it's over. */
    var isInterrupted = false
        private set
    /** Whether the mic was on when the interruption began, to put it back as it was. */
    private var micOnBeforeInterruption = false
    /** The link failed during the interruption; reported when it ends, not into the call. */
    private var lostDuringInterruption: RealtimeVoiceConnectionLoss? = null

    /** Ends the session when its connection is gone (CONTRACT §6). One per peer connection. */
    private var peerWatch: PeerWatch? = null
    /** Which [connect] owns the fields above. */
    private val attempts = ConnectAttempts()
    /**
     * Why the last [connect] failed: its step, and the calls endpoint's host and HTTP status. Null
     * while connecting and after a connect that worked.
     */
    var connectFailure: RealtimeVoiceConnectFailure? = null
        private set

    private val audioEvents = object : AudioRouting.Events {
        override fun onInterrupted() = pauseForInterruption()
        override fun onResumed() = resumeAfterInterruption()
    }

    /** What is sent when, and which callback each server event becomes (VoiceEngine). */
    private val engine = VoiceEngine(config, send = { sendEvent(it) }, postDelayed = { ms, block -> main.postDelayed(block, ms) })
    private var levelPoller: Runnable? = null

    /** Largest message the data channel carries, from the negotiated SDP (null before/unlimited). */
    var negotiatedMaxMessageSize: Int? = null
        private set

    init {
        ensureInitialized(appContext)
        factory = PeerConnectionFactory.builder()
            .setAudioDeviceModule(audioDeviceModule)
            .createPeerConnectionFactory()
    }

    // MARK: Connection

    /**
     * Opens a connection. One already open is closed first, as on every engine. Throws
     * [kotlinx.coroutines.CancellationException] when a newer connect, a [reconnect] or a [shutdown] took over.
     */
    suspend fun connect() = attempts.run(
        closePrevious = {
            connectFailure = null
            engine.replaceConnection()
            if (peerConnection != null) {
                stopLevelMonitoring()
                isInterrupted = false; lostDuringInterruption = null
                audioStartedByConnect = true   // by the connect being replaced: stop it
                closeTransport()
            }
            audioStartedByConnect = false
        },
        // A failed connect leaves no peer connection, data channel or open mic track behind.
        onFailure = { step, e ->
            closeTransport()
            connectFailure = RealtimeVoiceConnectFailure(step, e, callsUrl)
        },
        connect = ::establishConnection,
    )

    private suspend fun establishConnection(attempt: ConnectAttempts.Attempt) {
        attempt.step = RealtimeVoiceConnectStep.SESSION
        val token = withConnectDeadline(RealtimeVoiceConnectStep.SESSION, config.connectTimeoutMs, connectClock) {
            tokenProvider.ephemeralToken()
        }
        attempt.check()
        engine.mintedTranscriptionModel = tokenProvider.transcriptionModel
        if (token.isEmpty() || !token.startsWith("ek_")) throw RealtimeVoiceError.NoSessionToken
        log("Got ephemeral token (length ${token.length})")

        attempt.step = RealtimeVoiceConnectStep.PEER
        isInterrupted = false; lostDuringInterruption = null
        audio.start(audioEvents)
        audioStartedByConnect = true
        stopWatchingPeer()
        val watch = PeerWatch(config.disconnectGraceMs, connectClock, ::connectionLost)
        peerWatch = watch
        val pc = factory.createPeerConnection(
            PeerConnection.RTCConfiguration(
                listOf(PeerConnection.IceServer.builder("stun:stun.l.google.com:19302").createIceServer())
            ).apply { sdpSemantics = PeerConnection.SdpSemantics.UNIFIED_PLAN },
            pcObserver(watch),
        ) ?: throw RealtimeVoiceError.PeerConnectionFailed
        peerConnection = pc

        attempt.step = RealtimeVoiceConnectStep.MIC
        val source = factory.createAudioSource(MediaConstraints())
        localAudioTrack = factory.createAudioTrack("audio0", source).also { pc.addTrack(it, listOf("stream0")) }

        attempt.step = RealtimeVoiceConnectStep.OFFER
        dataChannel = pc.createDataChannel(RealtimeProtocol.DATA_CHANNEL_LABEL, DataChannel.Init().apply { ordered = true })
            ?.also { it.registerObserver(dcObserver(it)) }

        val offer = pc.awaitSdp { obs -> createOffer(obs, MediaConstraints()) }
        attempt.check()
        pc.awaitSet { obs -> setLocalDescription(obs, offer) }
        attempt.check()
        attempt.step = RealtimeVoiceConnectStep.ANSWER
        val answerSdp = postOffer(offer.description, token)
        attempt.check()
        attempt.step = RealtimeVoiceConnectStep.REMOTE_DESCRIPTION
        pc.awaitSet { obs -> setRemoteDescription(obs, SessionDescription(SessionDescription.Type.ANSWER, answerSdp)) }
        attempt.check()
        if (!watch.connected()) throw RealtimeVoiceError.ConnectionLost
        negotiatedMaxMessageSize = RealtimeProtocol.negotiatedMaxMessageSize(offer.description, answerSdp)
        log("Connection established; data channel limit ${negotiatedMaxMessageSize ?: "unlimited"} bytes")
    }

    fun shutdown() = teardown(keepAnnouncements = false, notify = true)

    /**
     * Replaces a lost connection with a new one. Announcements ([instruct], [readText]) and context
     * ([addContext]) still waiting are kept and sent once it is ready; tool calls and turns of the
     * old conversation are dropped (a new session has none of it).
     */
    suspend fun reconnect() {
        teardown(keepAnnouncements = true, notify = false)
        connect()
    }

    /** Closes the peer connection, data channel and mic track, whoever opened them: the caller owns them. */
    private fun closeTransport() {
        stopWatchingPeer()
        engine.channelClosed()
        localAudioTrack?.setEnabled(false)
        dataChannel?.let { it.unregisterObserver(); it.close(); it.dispose() }
        dataChannel = null
        peerConnection?.dispose()
        peerConnection = null
        localAudioTrack = null
        remoteAudioTrack = null
        if (audioStartedByConnect) audio.stop()
        audioStartedByConnect = false
    }

    private fun stopWatchingPeer() { peerWatch?.stop(); peerWatch = null }

    /**
     * The connection went away by itself: nothing more can be sent, and what waits is kept for a
     * [reconnect], which is the app's decision. During a phone call it is held until the call ends.
     */
    private fun connectionLost(loss: RealtimeVoiceConnectionLoss) {
        log("Connection lost: ${loss.reason.wireName} (ICE ${loss.iceState})")
        engine.channelClosed()
        if (isInterrupted) { lostDuringInterruption = loss; return }
        listener?.onConnectionLost(loss)
        listener?.onError(RealtimeVoiceError.ConnectionLost)
    }

    private fun teardown(keepAnnouncements: Boolean, notify: Boolean) {
        attempts.supersede()
        stopWatchingPeer()
        stopLevelMonitoring()
        engine.reset(keepAnnouncements)
        localAudioTrack?.setEnabled(false)
        dataChannel?.let { it.unregisterObserver(); it.close(); it.dispose() }
        dataChannel = null
        peerConnection?.dispose()
        peerConnection = null
        localAudioTrack = null
        remoteAudioTrack = null
        isInterrupted = false; lostDuringInterruption = null
        audio.stop()
        if (notify) listener?.onDisconnect()
    }

    /** Releases the native factory. The controller can't be reused afterwards. */
    fun release() {
        attempts.supersede()   // a connect still running must not use the factory
        if (peerConnection != null) shutdown()
        factory.dispose()
        audioDeviceModule.release()
    }

    // MARK: Speaking

    /**
     * Adds [text] as a USER turn (prefixed with [VoiceConfig.systemSpeakDirectivePrefix]) and asks
     * for a reply, so the session instructions govern it. A session prompt that answers turns not
     * addressed to the assistant with a stock line will answer this one that way too: use
     * [instruct] for an announcement.
     */
    fun speak(text: String) = engine.speak(text)

    /**
     * Asks for a reply governed by [instructions] alone: `response.create` with
     * `response.instructions`, which REPLACE the session instructions for that one response. No
     * conversation item is added. Queued in order with [speak] while not ready or while a
     * response is in progress, and after the whole answer (tool calls included).
     *
     * [metadata] is echoed on this response's `response.created` / `response.done`, so the app can
     * tell its own response (an announcement) from the ones the server starts.
     */
    fun instruct(instructions: String, metadata: Map<String, String>? = null) = engine.instruct(instructions, metadata)

    /**
     * Takes back [instruct] calls tagged with [metadata] that the app no longer wants spoken: dropped
     * if still waiting, cancelled if their response is running or as soon as it is created.
     */
    fun withdrawInstructions(metadata: Map<String, String>) = engine.withdrawInstructions(metadata)

    /** Reads [text] word for word, ahead of anything queued; a newer read replaces one still waiting. */
    fun readText(text: String, verbatimPrefix: String? = null) = engine.readText(text, verbatimPrefix)

    /**
     * Adds text the assistant should know, with no reply asked for. The assistant may use it in its
     * next answer to the person; nothing is spoken because of it.
     *
     * One `conversation.item.create` (a user message), no `response.create`. It isn't a response,
     * so it doesn't wait for one: when the session is ready it goes at once, even while a response
     * is running or a tool call is unanswered. Before then (connecting, or a reconnect in progress)
     * it waits and goes, in call order, as soon as the session is ready; [reconnect] keeps it,
     * [shutdown] drops it.
     *
     * [images] are attached to the same message after the text, one `input_image` each, in
     * order: a `data:image/…;base64,` URL (or any URL the Realtime API takes). The message travels
     * whole on the data channel, so size the images to the negotiated message limit: an event over
     * it is refused and nothing of it is sent.
     */
    fun addContext(text: String, images: List<String> = emptyList()) = engine.addContext(text, images)

    fun stopSpeaking() {
        if (engine.stopSpeaking()) listener?.onStopSpeaking()
    }

    fun forceStop() { stopSpeaking(); muteMic() }

    fun sendToolResult(callId: String, output: String) {
        if (!engine.sendToolResult(callId, output)) log("sendToolResult: not ready or no call $callId waiting, dropping it")
    }

    fun updateInstructions(instructions: String) = engine.updateInstructions(instructions)

    /**
     * Replaces what the transcriber expects (people and place names) for the rest of the
     * session and any reconnect. The whole `audio.input` is re-sent, turn detection included.
     */
    fun updateTranscription(prompt: String?, keywords: List<String>?) = engine.updateTranscription(prompt, keywords)

    // MARK: Microphone

    fun muteMic() { localAudioTrack?.setEnabled(false) }
    /** Opens the mic, except during an interruption: then it opens when the interruption ends. */
    fun unmuteMic() {
        if (isInterrupted) { micOnBeforeInterruption = true; return }
        localAudioTrack?.setEnabled(true)
    }

    // MARK: Interruptions (a phone call, another app taking the audio)

    private fun pauseForInterruption() {
        if (peerConnection == null || isInterrupted) return
        log("Audio interrupted (call or another app): pausing")
        isInterrupted = true
        peerWatch?.pause()   // the network often drops during a call and comes back after it
        micOnBeforeInterruption = localAudioTrack?.enabled() == true
        localAudioTrack?.setEnabled(false)
        remoteAudioTrack?.setEnabled(false)
        if (engine.hasActiveResponse) stopSpeaking()
        listener?.onAudioInterrupted()
    }

    private fun resumeAfterInterruption() {
        if (peerConnection == null || !isInterrupted) return
        isInterrupted = false
        val ice = peerConnection?.iceConnectionState()
        val loss = lostDuringInterruption
        val lost = loss != null || ice == PeerConnection.IceConnectionState.FAILED ||
            ice == PeerConnection.IceConnectionState.CLOSED
        lostDuringInterruption = null
        log("Audio interruption over: resuming${if (lost) " (link lost meanwhile)" else ""}")
        remoteAudioTrack?.setEnabled(true)
        if (micOnBeforeInterruption) localAudioTrack?.setEnabled(true)
        loss?.let { listener?.onConnectionLost(it) }
        listener?.onAudioInterruptionEnded(connectionLost = lost)
        peerWatch?.resume()
    }
    val isMuted: Boolean get() = localAudioTrack?.enabled() != true

    // MARK: Internals

    private val callsUrl: String get() = tokenProvider.realtimeCallsUrl ?: RealtimeProtocol.DEFAULT_CALLS_URL

    private suspend fun postOffer(sdp: String, token: String): String {
        val url = callsUrl
        log("Posting SDP offer to $url (${sdp.length} bytes)")
        return exchangeOffer(http, url, sdp, token, config.connectTimeoutMs, connectClock, ::log)
    }

    private fun sendEvent(event: JSONObject) {
        val dc = dataChannel
        if (dc == null || dc.state() != DataChannel.State.OPEN) { log("Data channel not open"); return }
        val bytes = event.toString().toByteArray()
        val type = event.optString("type", "unknown")
        val limit = negotiatedMaxMessageSize
        if (limit != null && bytes.size > limit) {
            log("Refusing $type: ${bytes.size} bytes exceeds the $limit-byte channel limit")
            listener?.onError(RealtimeVoiceMessageTooLarge(type, bytes.size, limit))
            return
        }
        if (!dc.send(DataChannel.Buffer(ByteBuffer.wrap(bytes), false))) log("Data channel refused $type")
    }

    private fun onChannelOpen(dc: DataChannel) {
        // Send the base session config first, THEN mark ready, so later context updates aren't
        // overwritten by it (same 0.5 s / 0.3 s pacing as the Swift kit).
        main.postDelayed({
            if (dc !== dataChannel) return@postDelayed   // a replaced connection
            sendEvent(engine.sessionConfig())
            val pending = engine.channelReady()
            startLevelMonitoring()
            pending?.let { main.postDelayed({ updateInstructions(it) }, 300) }
            main.postDelayed({ engine.processPendingSpeech() }, 500)
        }, 500)
    }

    private fun handleMessage(json: JSONObject) {
        if (json.optString("type") == "error") log("Error: ${json.optJSONObject("error")?.optString("message")}")
        engine.handleMessage(json)
    }

    /**
     * The current WebRTC audio stats, for app-side call-quality metrics. Null when there is no peer
     * connection. Sample it as often as needed; each call asks WebRTC afresh.
     */
    suspend fun statsReport(): RealtimeStatsReport? {
        val pc = peerConnection ?: return null
        return suspendCancellableCoroutine { cont ->
            pc.getStats { report ->
                val entries = report.statsMap.values.map { it.type to it.members }
                if (cont.isActive) cont.resume(RealtimeProtocol.statsReport(entries))
            }
        }
    }

    private fun startLevelMonitoring() {
        stopLevelMonitoring()
        val r = object : Runnable {
            override fun run() {
                peerConnection?.getStats { report ->
                    var level = 0f
                    for (s in report.statsMap.values) {
                        if (s.type == "media-source" && s.members["kind"] == "audio") {
                            (s.members["audioLevel"] as? Number)?.let { level = maxOf(level, it.toFloat()) }
                        }
                    }
                    main.post { listener?.onInputLevel(level) }
                }
                main.postDelayed(this, 100)
            }
        }
        levelPoller = r
        main.post(r)
    }

    private fun stopLevelMonitoring() {
        levelPoller?.let { main.removeCallbacks(it) }
        levelPoller = null
        listener?.onInputLevel(0f)
    }

    private fun pcObserver(watch: PeerWatch) = object : PeerConnection.Observer {
        override fun onSignalingChange(state: PeerConnection.SignalingState) { log("Signaling: $state") }
        override fun onIceConnectionChange(state: PeerConnection.IceConnectionState) {
            log("ICE: $state")
            main.post { watch.iceChanged(state.name.lowercase()) }   // the names are W3C's, in capitals
        }
        override fun onConnectionChange(state: PeerConnection.PeerConnectionState) {
            log("Connection: $state")
            if (state == PeerConnection.PeerConnectionState.CONNECTED) main.post { if (peerWatch === watch) listener?.onConnect() }
        }
        override fun onIceConnectionReceivingChange(receiving: Boolean) {}
        override fun onIceGatheringChange(state: PeerConnection.IceGatheringState) {}
        override fun onIceCandidate(candidate: IceCandidate) {}
        override fun onIceCandidatesRemoved(candidates: Array<out IceCandidate>) {}
        override fun onAddStream(stream: MediaStream) {
            stream.audioTracks.firstOrNull()?.let { track ->
                main.post { if (peerWatch === watch) { remoteAudioTrack = track; track.setEnabled(!isInterrupted) } }
            }
        }
        override fun onRemoveStream(stream: MediaStream) {}
        override fun onDataChannel(channel: DataChannel) {}
        override fun onRenegotiationNeeded() {}
        override fun onAddTrack(receiver: RtpReceiver, streams: Array<out MediaStream>) {
            (receiver.track() as? AudioTrack)?.let { track -> main.post { if (peerWatch === watch) remoteAudioTrack = track } }
        }
    }

    private fun dcObserver(dc: DataChannel) = object : DataChannel.Observer {
        override fun onBufferedAmountChange(previousAmount: Long) {}
        override fun onStateChange() {
            val state = dc.state()
            main.post {
                if (dc !== dataChannel) return@post   // a replaced connection
                log("Data channel: $state")
                when (state) {
                    DataChannel.State.OPEN -> onChannelOpen(dc)
                    DataChannel.State.CLOSED -> engine.channelClosed()
                    else -> {}
                }
            }
        }
        override fun onMessage(buffer: DataChannel.Buffer) {
            if (buffer.binary) return
            val bytes = ByteArray(buffer.data.remaining()).also { buffer.data.get(it) }
            val json = runCatching { JSONObject(String(bytes)) }.getOrNull() ?: return
            main.post { if (dc === dataChannel) handleMessage(json) }   // not a replaced connection's
        }
    }



    private companion object {
        @Volatile private var initialized = false
        fun ensureInitialized(context: Context) {
            if (initialized) return
            synchronized(this) {
                if (!initialized) {
                    PeerConnectionFactory.initialize(
                        PeerConnectionFactory.InitializationOptions.builder(context).createInitializationOptions()
                    )
                    initialized = true
                }
            }
        }
        fun log(msg: String) = Log.d("VoiceRTC", msg)
    }
}

private suspend fun PeerConnection.awaitSdp(block: PeerConnection.(SdpObserver) -> Unit): SessionDescription =
    suspendCancellableCoroutine { cont ->
        block(object : SdpObserver {
            override fun onCreateSuccess(sdp: SessionDescription) = cont.resume(sdp)
            override fun onCreateFailure(error: String?) = cont.resumeWithException(RealtimeVoiceError.InvalidSdp)
            override fun onSetSuccess() {}
            override fun onSetFailure(error: String?) {}
        })
    }

private suspend fun PeerConnection.awaitSet(block: PeerConnection.(SdpObserver) -> Unit): Unit =
    suspendCancellableCoroutine { cont ->
        block(object : SdpObserver {
            override fun onCreateSuccess(sdp: SessionDescription) {}
            override fun onCreateFailure(error: String?) {}
            override fun onSetSuccess() = cont.resume(Unit)
            override fun onSetFailure(error: String?) =
                cont.resumeWithException(RealtimeVoiceError.InvalidSdp.also { Log.w("VoiceRTC", "SDP set failed: $error") })
        })
    }
