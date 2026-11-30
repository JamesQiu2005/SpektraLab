package com.jegly.developcamera.camera

import android.view.KeyEvent

/**
 * The phone's buttons as a shutter: MainActivity hands key presses here, CameraScreen sets [handler] while it is
 * shown. Both volume buttons (as Google Camera does), and a dedicated camera button on phones that have one.
 *
 * Not the power button: Android never gives its presses to an app (the system keeps them for the screen, the
 * assistant and the double-press camera gesture). The manifest lists Develop Camera for that gesture instead.
 */
object ShutterKeys {
    val KEYS = setOf(KeyEvent.KEYCODE_VOLUME_UP, KeyEvent.KEYCODE_VOLUME_DOWN, KeyEvent.KEYCODE_CAMERA)

    /** (down) -> whether the key was used. Down arrives again while held (key repeat): the handler ignores those. */
    @Volatile var handler: ((Boolean) -> Boolean)? = null

    fun onKey(keyCode: Int, down: Boolean): Boolean = keyCode in KEYS && handler?.invoke(down) == true
}
