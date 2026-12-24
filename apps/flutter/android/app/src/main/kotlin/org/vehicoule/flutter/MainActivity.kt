package org.vehicoule.flutter

import android.content.Intent
import android.net.Uri
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.lifecycleScope
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/**
 * Blood-only Android host. Native file/folder pickers, audio, downloads and
 * local-folder channels attach directly; the legacy Pigeon playback bridges
 * live only in the `vehicoule` reference repository.
 */
class MainActivity : FlutterActivity() {
    private val picker = DocumentPickerSlot<Uri>()
    private var bloodAudioBridge: BloodAudioBridge? = null
    private var bloodLocalAudioChannel: MethodChannel? = null
    private var bloodLocalAudioJob: Job? = null
    private var bloodDownloadsBridge: BloodDownloadsBridge? = null
    private var bloodLocalFoldersBridge: BloodLocalFoldersBridge? = null

    private fun detachBloodLocalAudio() {
        bloodLocalAudioJob?.cancel()
        bloodLocalAudioJob = null
        bloodLocalAudioChannel?.setMethodCallHandler(null)
        bloodLocalAudioChannel = null
    }

    private fun detachBloodDownloads() {
        bloodDownloadsBridge?.release()
        bloodDownloadsBridge = null
    }

    private fun attachBloodDownloads(messenger: BinaryMessenger) {
        detachBloodDownloads()
        bloodDownloadsBridge = BloodDownloadsBridge(applicationContext).also {
            it.attach(messenger)
        }
    }

    private fun detachBloodLocalFolders() {
        bloodLocalFoldersBridge?.release()
        bloodLocalFoldersBridge = null
    }

    private fun attachBloodLocalFolders(messenger: BinaryMessenger) {
        detachBloodLocalFolders()
        bloodLocalFoldersBridge = BloodLocalFoldersBridge(
            appContext = applicationContext,
            pickFolder = {
                picker.pick(
                    request = PickerRequest.FOLDER,
                    canLaunch = {
                        !isFinishing && !isDestroyed &&
                            lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED)
                    },
                    launch = { request -> startActivityForResult(folderPickerIntent(), request.code) },
                )
            },
        ).also { it.attach(messenger) }
    }

    private fun attachBloodLocalAudio(messenger: BinaryMessenger) {
        detachBloodLocalAudio()
        val channel = MethodChannel(messenger, BLOOD_LOCAL_AUDIO_CHANNEL)
        bloodLocalAudioChannel = channel
        channel.setMethodCallHandler { call, result ->
            if (call.method != "pickAudio") {
                result.notImplemented()
            } else if (call.arguments != null || bloodLocalAudioJob?.isActive == true) {
                result.error("failed", null, null)
            } else {
                bloodLocalAudioJob = lifecycleScope.launch {
                    try {
                        val outcome = picker.pick(
                            request = PickerRequest.AUDIO,
                            canLaunch = {
                                !isFinishing && !isDestroyed &&
                                    lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED)
                            },
                            launch = { request ->
                                startActivityForResult(audioPickerIntent(), request.code)
                            },
                        )
                        when (outcome) {
                            PickerOutcome.Cancelled -> result.success(null)
                            PickerOutcome.Failed -> result.error("failed", null, null)
                            is PickerOutcome.Selected -> {
                                val imported = withContext(Dispatchers.IO) {
                                    importBloodLocalAudio(applicationContext, outcome.value)
                                }
                                result.success(imported.toMap())
                            }
                        }
                    } catch (cancelled: CancellationException) {
                        throw cancelled
                    } catch (_: InvalidBloodLocalAudioException) {
                        result.error("invalid_audio", null, null)
                    } catch (_: Throwable) {
                        result.error("failed", null, null)
                    }
                }
            }
        }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (!picker.onResult(requestCode, resultCode == RESULT_OK, data?.data)) {
            super.onActivityResult(requestCode, resultCode, data)
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val messenger = flutterEngine.dartExecutor.binaryMessenger
        attachBloodLocalAudio(messenger)
        attachBloodDownloads(messenger)
        attachBloodLocalFolders(messenger)
        bloodAudioBridge?.release()
        bloodAudioBridge = BloodAudioBridge(applicationContext).also {
            it.attach(messenger)
        }
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        picker.cancel()
        detachBloodLocalAudio()
        detachBloodDownloads()
        detachBloodLocalFolders()
        bloodAudioBridge?.release()
        bloodAudioBridge = null
        super.cleanUpFlutterEngine(flutterEngine)
    }

    override fun onDestroy() {
        picker.cancel()
        detachBloodLocalAudio()
        detachBloodDownloads()
        detachBloodLocalFolders()
        bloodAudioBridge?.release()
        bloodAudioBridge = null
        super.onDestroy()
    }
}
