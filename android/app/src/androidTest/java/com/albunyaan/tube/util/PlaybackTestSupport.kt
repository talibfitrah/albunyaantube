package com.albunyaan.tube.util

import android.content.Context
import android.net.Uri
import androidx.media3.common.MediaItem
import androidx.media3.exoplayer.ExoPlayer
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder

/** Real playback with no network: plays a minute of generated silence (a mono 8 kHz WAV). Call on the main thread. */
fun ExoPlayer.playSilence(context: Context) {
    setMediaItem(MediaItem.fromUri(Uri.fromFile(silenceFile(context))))
    prepare()
    play()
}

/** A minute of silence, written once: a real local file for the player to play. */
fun silenceFile(context: Context): File {
    val file = File(context.cacheDir, "silence.wav")
    if (!file.exists()) {
        val data = 8_000 * 2 * 60
        file.writeBytes(
            ByteBuffer.allocate(44 + data).order(ByteOrder.LITTLE_ENDIAN)
                .put("RIFF".toByteArray()).putInt(36 + data).put("WAVEfmt ".toByteArray())
                .putInt(16).putShort(1).putShort(1).putInt(8_000).putInt(16_000).putShort(2).putShort(16)
                .put("data".toByteArray()).putInt(data)
                .array()
        )
    }
    return file
}
