package com.jegly.developcamera.photo

import android.content.Context
import com.jegly.developcamera.camera.Shot
import com.jegly.developcamera.engine.RawFrame
import com.jegly.developcamera.engine.RawWindow
import java.io.File
import java.io.FileOutputStream
import java.nio.ByteBuffer

/**
 * For tuning the burst merge (raw_burst.cpp) on a desktop against real frames: with the file
 * files/dump_bursts present (adb shell run-as com.jegly.developcamera touch files/dump_bursts), each virtual-lens
 * burst is also written to files/bursts/<time>/ in the app's private storage: the reference frame and its metadata
 * (meta.txt, ref.raw, shading.f32) and each window (b<i>.raw). Off unless that file exists; nothing leaves the
 * phone unless pulled over adb.
 */
object BurstDump {
    fun maybeSave(context: Context, raw: RawFrame, burst: List<RawWindow>, aspect: Double, shot: Shot) {
        if (!File(context.filesDir, "dump_bursts").exists()) return
        runCatching {
            val dir = File(context.filesDir, "bursts/${shot.timeMillis}").apply { mkdirs() }
            fun floats(a: FloatArray?) = a?.joinToString(" ") ?: ""
            val meta = buildString {
                appendLine("w ${raw.width}"); appendLine("h ${raw.height}"); appendLine("rowStride ${raw.rowStride}")
                appendLine("cfa ${raw.cfa}"); appendLine("black ${floats(raw.black)}"); appendLine("white ${raw.white}")
                appendLine("neutral ${floats(raw.neutral)}"); appendLine("forward ${floats(raw.forward)}")
                appendLine("shadingW ${raw.shadingW}"); appendLine("shadingH ${raw.shadingH}")
                appendLine("distortion ${floats(raw.distortion)}"); appendLine("intrinsics ${floats(raw.intrinsics)}")
                appendLine("noise ${floats(raw.noise)}"); appendLine("zoom ${shot.zoom}"); appendLine("aspect $aspect")
                appendLine("gain ${shot.gain}"); appendLine("previewMedian ${shot.previewMedian}")
                appendLine("frames ${burst.size}")
                burst.forEachIndexed { i, b -> appendLine("window $i ${b.ox} ${b.oy} ${b.width} ${b.height} ${b.rowStride}") }
            }
            File(dir, "meta.txt").writeText(meta)
            write(File(dir, "ref.raw"), raw.data)
            File(dir, "shading.f32").outputStream().use { os ->
                val b = ByteBuffer.allocate(raw.shading.size * 4).order(java.nio.ByteOrder.LITTLE_ENDIAN)
                raw.shading.forEach { b.putFloat(it) }
                os.write(b.array())
            }
            burst.forEachIndexed { i, b -> write(File(dir, "b$i.raw"), b.data) }
        }
    }

    private fun write(f: File, data: ByteBuffer) {
        FileOutputStream(f).channel.use { it.write(data.duplicate().apply { rewind() }) }
    }
}
