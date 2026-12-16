package com.romanslack.dual_cameras_android.camera

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.util.Log
import android.view.Surface
import androidx.camera.core.Camera
import androidx.camera.core.CameraSelector
import androidx.camera.core.ConcurrentCamera
import androidx.camera.core.Preview
import androidx.camera.core.UseCaseGroup
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleOwner
import androidx.lifecycle.LifecycleRegistry
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executor
import kotlin.math.roundToInt

/**
 * Binds the front + back cameras concurrently (CameraX) and delivers each
 * feed into one of the GL compositor's [Surface]s. We deliberately do NOT use
 * CompositionSettings — the cameras are texture sources only (MASTER_PLAN §4).
 */
class CameraSource(private val context: Context) {

    private val mainHandler = Handler(Looper.getMainLooper())
    private val mainExecutor = Executor { mainHandler.post(it) }
    private val lifecycle = SimpleLifecycleOwner()
    private var provider: ProcessCameraProvider? = null
    private var boundCameras: List<Camera> = emptyList()
    @Volatile private var released = false

    fun bind(
        backSurface: Surface,
        frontSurface: Surface,
        onResolution: (isFront: Boolean, width: Int, height: Int) -> Unit,
        onRotation: (isFront: Boolean, degrees: Int) -> Unit,
        onError: (Throwable) -> Unit,
    ) {
        val future = ProcessCameraProvider.getInstance(context)
        future.addListener({
            // release() may have run while the provider future was in
            // flight (activity destroyed/relaunched before CameraX was
            // ready, gate run 49797107318 attempt 2): never start the
            // lifecycle or bind cameras for a released session.
            if (released) return@addListener
            try {
                val cameraProvider = future.get()
                provider = cameraProvider
                cameraProvider.unbindAll()
                Log.i(TAG, "provider ready; concurrentInfos=${cameraProvider.availableConcurrentCameraInfos.size}")

                // Let each camera run its NATIVE resolution/aspect — forcing
                // 16:9 makes the HAL pre-stretch the sensor's 4:3, which we
                // can't undo. The compositor center-crops to fit the canvas.
                val backPreview = Preview.Builder().build().also {
                    it.setSurfaceProvider(mainExecutor) { request ->
                        Log.i(TAG, "back surface requested ${request.resolution}")
                        onResolution(false, request.resolution.width, request.resolution.height)
                        request.provideSurface(backSurface, mainExecutor) {
                            Log.i(TAG, "back surface released ${it.resultCode}")
                        }
                    }
                }
                val frontPreview = Preview.Builder().build().also {
                    it.setSurfaceProvider(mainExecutor) { request ->
                        Log.i(TAG, "front surface requested ${request.resolution}")
                        onResolution(true, request.resolution.width, request.resolution.height)
                        request.provideSurface(frontSurface, mainExecutor) {
                            Log.i(TAG, "front surface released ${it.resultCode}")
                        }
                    }
                }
                val backConfig = ConcurrentCamera.SingleCameraConfig(
                    CameraSelector.DEFAULT_BACK_CAMERA,
                    UseCaseGroup.Builder().addUseCase(backPreview).build(),
                    lifecycle,
                )
                val frontConfig = ConcurrentCamera.SingleCameraConfig(
                    CameraSelector.DEFAULT_FRONT_CAMERA,
                    UseCaseGroup.Builder().addUseCase(frontPreview).build(),
                    lifecycle,
                )
                lifecycle.start()
                val cam = cameraProvider.bindToLifecycle(listOf(backConfig, frontConfig))
                boundCameras = cam.cameras
                Log.i(TAG, "bindToLifecycle OK; cameras=${cam.cameras.size}")
                for (camera in cam.cameras) {
                    val info = camera.cameraInfo
                    val isFront = info.lensFacing == CameraSelector.LENS_FACING_FRONT
                    // Issue #48: log the zoom range the lens switch
                    // enforces, so the phone run can report it next to the
                    // probe list (ratios only, no secrets).
                    val zoom = info.zoomState.value
                    val zoomRange = zoom?.let { "${it.minZoomRatio}..${it.maxZoomRatio}" }
                        ?: "unknown"
                    Log.i(TAG, "${if (isFront) "front" else "back"} sensorRotation=${info.sensorRotationDegrees} zoomRange=$zoomRange")
                    onRotation(isFront, info.sensorRotationDegrees)
                }
            } catch (t: Throwable) {
                Log.e(TAG, "bind failed", t)
                onError(t)
            }
        }, mainExecutor)
    }

    /**
     * Unbind the cameras and destroy the lifecycle owner, SYNCHRONOUSLY.
     *
     * This used to post the unbind to the main thread and return at once —
     * the cameras stayed bound while the caller (releaseSession) went on to
     * tear down the GL thread and release the camera SurfaceTextures. A
     * frame still in flight from the bound camera then fired
     * onFrameAvailable -> drawFrame -> backSt.updateTexImage() on an
     * abandoned texture: FATAL EXCEPTION on dcr-gl, process death
     * (smoke run 43566987624, 0.35 s after resume — the first run with the
     * #13 resume re-init, which is the first path that disposes a live
     * session). The unbind must be complete before the GL teardown starts.
     * Runs inline when already on the main thread (Pigeon calls arrive
     * there); otherwise posts and waits, so this can never deadlock.
     */
    fun release() {
        released = true
        val work = {
            try {
                provider?.unbindAll()
            } catch (_: Throwable) {
            }
            lifecycle.stop()
            provider = null
            boundCameras = emptyList()
        }
        if (Looper.myLooper() == Looper.getMainLooper()) {
            work()
        } else {
            val latch = CountDownLatch(1)
            mainHandler.post {
                try {
                    work()
                } finally {
                    latch.countDown()
                }
            }
            latch.await()
        }
    }

    /**
     * Zoom range the lens switch enforces for one facing (issue #48):
     * the bound camera's CameraX [androidx.camera.core.ZoomState] range —
     * the same range [setLensZoom] checks. Null when nothing is bound for
     * that facing or the zoom state is not available yet (e.g. the probe
     * runs before bind completes); the probe then falls back to the
     * logical camera's Camera2 zoom range.
     */
    fun zoomRange(front: Boolean): Pair<Float, Float>? {
        val camera = cameraFor(front) ?: return null
        val state = try {
            camera.cameraInfo.zoomState.value
        } catch (_: Throwable) {
            null
        } ?: return null
        return state.minZoomRatio to state.maxZoomRatio
    }

    /**
     * Lens switch (issue #20): apply a zoom ratio to one facing's bound camera.
     * CameraX switches the physical camera internally when the ratio crosses
     * a physical switch point, so no rebind is needed and this is safe while
     * recording. Reports false (via [onResult]) when nothing is bound for
     * that facing or the ratio is outside the camera's zoom range — the
     * caller reports that instead of silently clamping to a different lens.
     *
     * Issue #53: the verdict is async — CameraControl.setZoomRatio
     * returns a ListenableFuture whose completion is the real verdict; the
     * synchronous return only proves the request was accepted. The future
     * is awaited with a listener on [mainExecutor] (never a platform-thread
     * block), and the 'ok' log fires only after it completes successfully.
     * [onResult] is invoked exactly once, on the main thread, on every path.
     */
    fun setLensZoom(front: Boolean, ratio: Float, onResult: (Boolean) -> Unit) {
        val camera = cameraFor(front)
        if (camera == null) {
            Log.i(TAG, "setLensZoom(front=$front ratio=$ratio) rejected: no bound camera")
            onResult(false)
            return
        }
        try {
            val state = camera.cameraInfo.zoomState.value
            if (state == null) {
                Log.i(TAG, "setLensZoom(front=$front ratio=$ratio) rejected: no zoom state")
                onResult(false)
                return
            }
            if (ratio < state.minZoomRatio || ratio > state.maxZoomRatio) {
                Log.i(TAG, "setLensZoom(front=$front ratio=$ratio) rejected: outside zoomRange=${state.minZoomRatio}..${state.maxZoomRatio}")
                onResult(false)
                return
            }
            val future = camera.cameraControl.setZoomRatio(ratio)
            future.addListener({
                try {
                    future.get()
                    Log.i(TAG, "setLensZoom(front=$front ratio=$ratio) ok zoomRange=${state.minZoomRatio}..${state.maxZoomRatio}")
                    onResult(true)
                } catch (t: Throwable) {
                    Log.w(TAG, "setLensZoom(front=$front ratio=$ratio) rejected: async zoom failed", t)
                    onResult(false)
                }
            }, mainExecutor)
        } catch (t: Throwable) {
            Log.w(TAG, "setLensZoom failed", t)
            onResult(false)
        }
    }

    private fun cameraFor(front: Boolean): Camera? {
        val facing = if (front) {
            CameraSelector.LENS_FACING_FRONT
        } else {
            CameraSelector.LENS_FACING_BACK
        }
        return boundCameras.firstOrNull { it.cameraInfo.lensFacing == facing }
    }

    /**
     * Sony-style EV dial: apply exposure compensation to both cameras.
     * Converts EV to the nearest compensation index via each camera's
     * [androidx.camera.core.ExposureState] and clamps to its range.
     * No-op for cameras without support; never throws.
     */
    fun setExposureCompensation(ev: Double) {
        for (camera in boundCameras) {
            try {
                val state = camera.cameraInfo.exposureState
                if (!state.isExposureCompensationSupported) continue
                val step = state.exposureCompensationStep.toDouble()
                if (step <= 0.0) continue
                val range = state.exposureCompensationRange
                val index = (ev / step).roundToInt().coerceIn(range.lower, range.upper)
                camera.cameraControl.setExposureCompensationIndex(index)
            } catch (t: Throwable) {
                Log.w(TAG, "setExposureCompensation failed", t)
            }
        }
    }

    /**
     * Intersection of both cameras' exposure-compensation ranges, in EV as
     * (minEv, maxEv, stepEv). Returns (0, 0, 0) when nothing is bound or
     * either camera lacks support.
     */
    fun exposureCompensationRange(): Triple<Double, Double, Double> {
        var minEv = Double.NEGATIVE_INFINITY
        var maxEv = Double.POSITIVE_INFINITY
        var stepEv = 0.0
        var count = 0
        for (camera in boundCameras) {
            val state = try {
                camera.cameraInfo.exposureState
            } catch (t: Throwable) {
                return Triple(0.0, 0.0, 0.0)
            }
            if (!state.isExposureCompensationSupported) return Triple(0.0, 0.0, 0.0)
            val step = state.exposureCompensationStep.toDouble()
            if (step <= 0.0) return Triple(0.0, 0.0, 0.0)
            val range = state.exposureCompensationRange
            minEv = maxOf(minEv, range.lower * step)
            maxEv = minOf(maxEv, range.upper * step)
            stepEv = maxOf(stepEv, step)
            count++
        }
        if (count == 0 || minEv >= maxEv) return Triple(0.0, 0.0, 0.0)
        return Triple(minEv, maxEv, stepEv)
    }

    private companion object {
        const val TAG = "DualCam"
    }

    /** Minimal always-resumed LifecycleOwner for the headless camera session. */
    private class SimpleLifecycleOwner : LifecycleOwner {
        private val registry = LifecycleRegistry(this)
        override val lifecycle: Lifecycle get() = registry

        fun start() {
            registry.currentState = Lifecycle.State.RESUMED
        }

        fun stop() {
            // Gate run 49797107318 attempt 2: the activity was destroyed
            // (relaunch on cold fresh install) before bind()'s async
            // provider future called start(), so the registry was still
            // INITIALIZED and moving straight to DESTROYED threw
            // IllegalStateException, killing the process in
            // onDetachedFromEngine. Nothing is bound before start(), so
            // there is nothing to destroy; stay INITIALIZED. Idempotent:
            // a second stop() after DESTROYED is also a no-op.
            val state = registry.currentState
            if (state != Lifecycle.State.INITIALIZED &&
                state != Lifecycle.State.DESTROYED
            ) {
                registry.currentState = Lifecycle.State.DESTROYED
            }
        }
    }
}
