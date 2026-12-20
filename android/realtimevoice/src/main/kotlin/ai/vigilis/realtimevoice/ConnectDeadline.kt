package ai.vigilis.realtimevoice

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import okhttp3.Call
import okhttp3.Callback
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response
import java.io.IOException
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException

/*
 * The connect deadline (CONTRACT §6): each network step of VoiceController.connect, the token mint
 * and the SDP exchange, gets [VoiceConfig.connectTimeoutMs]. Pure (no WebRTC or Android), so the
 * JVM tests drive it with their own clock.
 */

/**
 * Schedules a block after a delay and returns a function that cancels it. VoiceController posts
 * to the main looper; tests keep the blocks and run them.
 */
typealias ConnectClock = (delayMs: Long, block: () -> Unit) -> () -> Unit

/**
 * Runs one connect step against [timeoutMs]. Past it, [work] is cancelled and this throws
 * [RealtimeVoiceConnectTimeout], whether or not [work] stops. 0 or less: no deadline.
 */
internal suspend fun <T> withConnectDeadline(
    step: RealtimeVoiceConnectStep,
    timeoutMs: Int,
    clock: ConnectClock,
    work: suspend () -> T,
): T {
    if (timeoutMs <= 0) return work()
    // The step runs outside the caller's job, so a step that ignores cancellation cannot hold the
    // caller past the deadline.
    val scope = CoroutineScope(currentCoroutineContext().minusKey(Job))
    var result: Result<T>? = null
    val job = scope.launch { result = runCatching { work() } }
    return suspendCancellableCoroutine { cont ->
        val settled = AtomicBoolean(false)
        val cancelTimer = clock(timeoutMs.toLong()) {
            if (settled.compareAndSet(false, true)) {
                job.cancel()
                cont.resumeWithException(RealtimeVoiceConnectTimeout(step, timeoutMs))
            }
        }
        job.invokeOnCompletion {
            if (!settled.compareAndSet(false, true)) return@invokeOnCompletion
            cancelTimer()
            val outcome = result ?: Result.failure(it ?: IllegalStateException("connect step ended without a result"))
            outcome.fold({ value -> cont.resume(value) }, { error -> cont.resumeWithException(error) })
        }
        cont.invokeOnCancellation {
            if (settled.compareAndSet(false, true)) { cancelTimer(); job.cancel() }
        }
    }
}

/**
 * Posts the SDP offer to [url] and returns the answer's SDP, within the `answer` deadline. The
 * request and the answer body share one deadline; past it the OkHttp call is cancelled.
 */
internal suspend fun exchangeOffer(
    http: OkHttpClient,
    url: String,
    sdp: String,
    token: String,
    timeoutMs: Int,
    clock: ConnectClock,
    log: (String) -> Unit = {},
): String {
    val request = Request.Builder().url(url)
        .header("Authorization", "Bearer $token")
        .post(sdp.toRequestBody("application/sdp".toMediaType()))
        .build()
    val call = http.newCall(request)
    return withConnectDeadline(RealtimeVoiceConnectStep.ANSWER, timeoutMs, clock) {
        call.answer(log)
    }
}

/** Runs the call; cancelling the coroutine cancels the call, the body read included. */
private suspend fun Call.answer(log: (String) -> Unit): String = suspendCancellableCoroutine { cont ->
    cont.invokeOnCancellation { cancel() }
    enqueue(object : Callback {
        override fun onFailure(call: Call, e: IOException) {
            log("Network error: $e")
            cont.resumeWithException(RealtimeVoiceError.OpenAIConnectionFailed)
        }

        override fun onResponse(call: Call, response: Response) {
            val outcome = runCatching { response.use { answerSdp(it) } }
                .recoverCatching { e -> if (e is IOException) { log("Network error: $e"); throw RealtimeVoiceError.OpenAIConnectionFailed } else throw e }
            outcome.fold({ cont.resume(it) }, { cont.resumeWithException(it) })
        }
    })
}

private fun answerSdp(response: Response): String {
    val body = response.body.string()
    if (!response.isSuccessful) {
        val isJson = response.header("Content-Type")?.contains("application/json") == true
        throw RealtimeVoiceError.OpenAIConnectionFailedWithDetails(response.code, RealtimeProtocol.errorMessage(body, isJson))
    }
    return body.ifEmpty { throw RealtimeVoiceError.InvalidSdp }
}
