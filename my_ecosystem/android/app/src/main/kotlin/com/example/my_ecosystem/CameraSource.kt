package com.example.my_ecosystem

import android.annotation.SuppressLint
import android.content.Context
import android.graphics.SurfaceTexture
import android.hardware.camera2.CameraCaptureSession
import android.hardware.camera2.CameraCharacteristics
import android.hardware.camera2.CameraDevice
import android.hardware.camera2.CameraManager
import android.hardware.camera2.CaptureRequest
import android.media.MediaCodec
import android.os.Handler
import android.os.HandlerThread
import android.util.Range
import android.util.Size
import android.view.OrientationEventListener
import android.view.Surface
import org.json.JSONObject
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlin.math.abs

/**
 * A camera as a [CaptureSource] for [VideoStream] (finding a lost phone):
 * frames go from Camera2 straight into the hardware encoder's surface.
 *
 * The picture comes as the sensor sees it; [rotation] (clockwise degrees)
 * tells the viewer how to turn it upright for a phone held normally, and
 * [upright] for how it's held right now (on its side on a stand, as a webcam):
 * the viewer gets `upright` in `OK` and a config packet `{"upright": deg}`
 * each time it changes.
 */
class CameraSource(ctx: Context, wanted: String) : CaptureSource {
    private val manager = ctx.getSystemService(CameraManager::class.java)
    private val thread = HandlerThread("camera").apply { start() }
    private val handler = Handler(thread.looper)
    private val id: String
    private val size: Size
    val facing: String
    val rotation: Int
    /** Which cameras this phone has: "back", "front". */
    val facings: List<String>
    /** Clockwise degrees that turn the picture upright the way the phone is held now. */
    @Volatile var upright: Int = 0
        private set
    @Volatile private var held = -1 // how the phone is turned (0, 90, 180, 270), -1 = not known yet
    @Volatile private var stream: VideoStream? = null
    private val orientation: OrientationEventListener
    @Volatile private var device: CameraDevice? = null
    @Volatile private var session: CameraCaptureSession? = null
    @Volatile private var failed = false
    @Volatile private var lastError = 0 // why the last open failed (CameraDevice.StateCallback.ERROR_*, BUSY)
    @Volatile private var released: CountDownLatch? = null // counts down when the open device is fully closed
    private val closing = java.util.concurrent.atomic.AtomicBoolean(false)

    init {
        val all = manager.cameraIdList.mapNotNull { cid ->
            val f = try {
                manager.getCameraCharacteristics(cid).get(CameraCharacteristics.LENS_FACING)
            } catch (_: Exception) {
                null
            }
            when (f) {
                CameraCharacteristics.LENS_FACING_BACK -> cid to "back"
                CameraCharacteristics.LENS_FACING_FRONT -> cid to "front"
                else -> null
            }
        }
        check(all.isNotEmpty()) { "no camera" }
        facings = all.map { it.second }.distinct()
        val pick = all.firstOrNull { it.second == wanted } ?: all.first()
        id = pick.first
        facing = pick.second
        val ch = manager.getCameraCharacteristics(id)
        rotation = ch.get(CameraCharacteristics.SENSOR_ORIENTATION) ?: 0
        val map = ch.get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP)
        val sizes = map?.getOutputSizes(MediaCodec::class.java) ?: map?.getOutputSizes(SurfaceTexture::class.java)
        size = choose(sizes?.toList().orEmpty())
        upright = rotation
        orientation = object : OrientationEventListener(ctx.applicationContext) {
            override fun onOrientationChanged(deg: Int) {
                if (deg == ORIENTATION_UNKNOWN) return // lying flat: keep the last
                val q = (deg + 45) / 90 % 4 * 90
                val off = abs(((deg - q + 540) % 360) - 180) // how far from that quarter's middle
                if (q == held || (held >= 0 && off > 30)) return // near a boundary: no flip-flopping
                held = q
                // as Camera2's JPEG_ORIENTATION: the front camera turns the other way
                val up = if (facing == "front") (rotation - q + 360) % 360 else (rotation + q) % 360
                if (up != upright) {
                    upright = up
                    stream?.tell(JSONObject().put("upright", up))
                }
            }
        }
        if (orientation.canDetectOrientation()) orientation.enable()
    }

    /** About 720p, with sides the encoder takes as they are (multiples of 16). */
    private fun choose(sizes: List<Size>): Size {
        val ok = sizes.filter { it.width % 16 == 0 && it.height % 16 == 0 && maxOf(it.width, it.height) <= 1280 }
        return ok.firstOrNull { it.width == 1280 && it.height == 720 }
            ?: ok.maxByOrNull { it.width * it.height - abs(it.width * 9 - it.height * 16) * 10 }
            ?: sizes.minByOrNull { abs(it.width - 1280) + abs(it.height - 720) }
            ?: Size(640, 480)
    }

    override fun displaySize() = Triple(size.width, size.height, 160)

    @SuppressLint("MissingPermission")
    private fun open(): Boolean {
        val opened = CountDownLatch(1)
        val gone = CountDownLatch(1)
        released = gone
        lastError = 0
        try {
            manager.openCamera(id, object : CameraDevice.StateCallback() {
                override fun onOpened(d: CameraDevice) {
                    device = d
                    opened.countDown()
                }

                override fun onDisconnected(d: CameraDevice) {
                    d.close()
                    if (device === d) device = null
                    lastError = BUSY // another client took it
                    failed = true
                    opened.countDown()
                }

                override fun onError(d: CameraDevice, error: Int) {
                    d.close()
                    if (device === d) device = null
                    lastError = error
                    failed = true
                    opened.countDown()
                }

                override fun onClosed(d: CameraDevice) {
                    gone.countDown()
                }
            }, handler)
        } catch (e: android.hardware.camera2.CameraAccessException) {
            lastError = if (e.reason == android.hardware.camera2.CameraAccessException.CAMERA_IN_USE ||
                e.reason == android.hardware.camera2.CameraAccessException.MAX_CAMERAS_IN_USE) BUSY else -2
            failed = true
            opened.countDown()
        } catch (_: Exception) {
            lastError = -2
            failed = true
            opened.countDown()
        }
        opened.await(6, TimeUnit.SECONDS)
        return device != null
    }

    override fun prepare(stream: VideoStream): Boolean {
        this.stream = stream
        stream.tell(JSONObject().put("upright", upright)) // it may have changed since `OK`
        // Switching back <-> front, the camera just closed can take a moment to be free again
        // (most phones open one camera at a time): wait for it rather than fail.
        for (attempt in 0 until 8) {
            if (open()) {
                failed = false
                return true
            }
            val busy = lastError == BUSY || lastError == CameraDevice.StateCallback.ERROR_CAMERA_IN_USE ||
                lastError == CameraDevice.StateCallback.ERROR_MAX_CAMERAS_IN_USE
            if (!busy || closing.get()) break
            Thread.sleep(250L + attempt * 100L)
        }
        // in use by another app, or Android doesn't allow the camera in the background right now
        stream.status("camera_unavailable")
        Thread.sleep(500)
        return false
    }

    override fun attach(surface: Surface, w: Int, h: Int, dpi: Int): Boolean {
        val d = device ?: return false
        val done = CountDownLatch(1)
        var ok = false
        try {
            @Suppress("DEPRECATION")
            d.createCaptureSession(listOf(surface), object : CameraCaptureSession.StateCallback() {
                override fun onConfigured(s: CameraCaptureSession) {
                    try {
                        val req = d.createCaptureRequest(CameraDevice.TEMPLATE_RECORD).apply {
                            addTarget(surface)
                            set(CaptureRequest.CONTROL_MODE, CaptureRequest.CONTROL_MODE_AUTO)
                            set(CaptureRequest.CONTROL_AE_TARGET_FPS_RANGE, Range(15, 30))
                        }
                        s.setRepeatingRequest(req.build(), null, handler)
                        session = s
                        ok = true
                    } catch (_: Exception) {
                    }
                    done.countDown()
                }

                override fun onConfigureFailed(s: CameraCaptureSession) {
                    done.countDown()
                }
            }, handler)
        } catch (_: Exception) {
            return false
        }
        done.await(6, TimeUnit.SECONDS)
        return ok
    }

    override fun detach(surface: Surface) {
        try {
            session?.close()
        } catch (_: Exception) {
        }
        session = null
    }

    override val alive get() = !failed

    /**
     * Closes the camera and returns once Android has really released it (bounded), so the
     * next preview - the other camera - can open it right away. Safe to call twice.
     */
    fun close() {
        if (!closing.compareAndSet(false, true)) {
            released?.await(2, TimeUnit.SECONDS)
            return
        }
        try {
            orientation.disable()
        } catch (_: Exception) {
        }
        stream = null
        try {
            session?.close()
        } catch (_: Exception) {
        }
        val d = device
        try {
            d?.close()
        } catch (_: Exception) {
        }
        if (d != null) released?.await(2, TimeUnit.SECONDS)
        session = null
        device = null
        thread.quitSafely()
    }

    private companion object {
        const val BUSY = -1
    }
}
