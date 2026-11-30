package net.oxog.phonebox.deskpanel.sidepane

import android.os.Handler
import android.os.Looper
import android.view.MotionEvent
import android.view.View
import kotlin.math.hypot

/**
 * Translates Android touch gestures into normalized Mac pointer/click/drag/scroll packets:
 * - Single finger tap/drag -> Mac left click & drag
 * - Long press without movement -> Mac right click
 * - Two-finger drag -> smooth Mac scroll
 */
class TouchInputHandler(
    private val onTouchPacket: (TouchPayload) -> Unit
) {
    private val mainHandler = Handler(Looper.getMainLooper())
    private var downX = 0f
    private var downY = 0f
    private var lastScrollX = 0f
    private var lastScrollY = 0f
    private var isScrolling = false
    private var rightClickFired = false
    private var longPressRunnable: Runnable? = null

    fun onTouch(view: View, event: MotionEvent): Boolean {
        val w = view.width.coerceAtLeast(1).toFloat()
        val h = view.height.coerceAtLeast(1).toFloat()
        val normX = (event.x / w).coerceIn(0f, 1f)
        val normY = (event.y / h).coerceIn(0f, 1f)

        when (event.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                isScrolling = false
                rightClickFired = false
                downX = event.x
                downY = event.y

                onTouchPacket(TouchPayload(SidePaneProtocol.TOUCH_MOVE, 1, normX, normY))
                onTouchPacket(TouchPayload(SidePaneProtocol.TOUCH_LEFT_DOWN, 1, normX, normY))

                cancelLongPress()
                val runnable = Runnable {
                    rightClickFired = true
                    onTouchPacket(TouchPayload(SidePaneProtocol.TOUCH_LEFT_UP, 1, normX, normY))
                    onTouchPacket(TouchPayload(SidePaneProtocol.TOUCH_RIGHT_CLICK, 1, normX, normY))
                }
                longPressRunnable = runnable
                mainHandler.postDelayed(runnable, 550L)
            }

            MotionEvent.ACTION_POINTER_DOWN -> {
                if (event.pointerCount == 2) {
                    cancelLongPress()
                    if (!isScrolling) {
                        isScrolling = true
                        onTouchPacket(TouchPayload(SidePaneProtocol.TOUCH_LEFT_UP, 1, normX, normY))
                    }
                    lastScrollX = (event.getX(0) + event.getX(1)) / 2f
                    lastScrollY = (event.getY(0) + event.getY(1)) / 2f
                }
            }

            MotionEvent.ACTION_MOVE -> {
                if (isScrolling && event.pointerCount >= 2) {
                    val midX = (event.getX(0) + event.getX(1)) / 2f
                    val midY = (event.getY(0) + event.getY(1)) / 2f
                    val dx = (midX - lastScrollX) * 0.7f
                    val dy = (midY - lastScrollY) * 0.7f
                    lastScrollX = midX
                    lastScrollY = midY
                    onTouchPacket(
                        TouchPayload(
                            action = SidePaneProtocol.TOUCH_SCROLL,
                            pointerCount = event.pointerCount.toByte(),
                            x = (midX / w).coerceIn(0f, 1f),
                            y = (midY / h).coerceIn(0f, 1f),
                            scrollDx = dx,
                            scrollDy = dy
                        )
                    )
                } else if (!rightClickFired && !isScrolling) {
                    if (hypot((event.x - downX).toDouble(), (event.y - downY).toDouble()) > 16.0) {
                        cancelLongPress()
                    }
                    onTouchPacket(TouchPayload(SidePaneProtocol.TOUCH_LEFT_DRAG, 1, normX, normY))
                }
            }

            MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                cancelLongPress()
                if (!rightClickFired && !isScrolling) {
                    onTouchPacket(TouchPayload(SidePaneProtocol.TOUCH_LEFT_UP, 1, normX, normY))
                }
                isScrolling = false
                rightClickFired = false
            }
        }
        return true
    }

    private fun cancelLongPress() {
        longPressRunnable?.let { mainHandler.removeCallbacks(it) }
        longPressRunnable = null
    }
}
