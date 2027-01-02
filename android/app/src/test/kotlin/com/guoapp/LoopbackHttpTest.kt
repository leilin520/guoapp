package com.guoapp

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class LoopbackHttpTest {

    @Test
    fun loopbackMp4Matches() {
        assertTrue(LoopbackHttp.isLoopbackMp4("http://127.0.0.1:8080/video.mp4"))
        assertTrue(LoopbackHttp.isLoopbackMp4("http://127.0.0.1/video.MP4?token=abc"))
        assertTrue(LoopbackHttp.isLoopbackMp4("http://localhost:9000/a/b.mp4#frag"))
        assertTrue(LoopbackHttp.isLoopbackMp4("http://[::1]:8080/video.mp4"))
    }

    @Test
    fun nonLoopbackOrNonMp4Rejected() {
        assertFalse(LoopbackHttp.isLoopbackMp4("https://127.0.0.1:8080/video.mp4"))
        assertFalse(LoopbackHttp.isLoopbackMp4("http://example.com/video.mp4"))
        assertFalse(LoopbackHttp.isLoopbackMp4("http://127.0.0.1:8080/index.m3u8"))
        assertFalse(LoopbackHttp.isLoopbackMp4("http://127.0.0.1:8080/video.mp4.ts"))
        assertFalse(LoopbackHttp.isLoopbackMp4("http://127.0.0.1.evil.com/video.mp4"))
        assertFalse(LoopbackHttp.isLoopbackMp4(""))
        assertFalse(LoopbackHttp.isLoopbackMp4("not a url"))
    }

    @Test
    fun eligibilityRequiresAndroid14AndNonLowMemory() {
        val url = "http://127.0.0.1:8080/video.mp4"
        assertTrue(LoopbackHttp.shouldUseOkHttp(34, lowMemory = false, url))
        assertTrue(LoopbackHttp.shouldUseOkHttp(35, lowMemory = false, url))
        assertFalse(LoopbackHttp.shouldUseOkHttp(33, lowMemory = false, url))
        assertFalse(LoopbackHttp.shouldUseOkHttp(34, lowMemory = true, url))
        assertFalse(
            LoopbackHttp.shouldUseOkHttp(34, lowMemory = false, "https://example.com/v.mp4"),
        )
    }

    @Test
    fun videoOutputResolution() {
        val normal = listOf("google", "Pixel", "tensor")
        val greenEdge = listOf("Hisilicon", "海精灵S1", "H726")
        assertEquals("standard", LoopbackHttp.resolveAndroidVideoOutput("standard", greenEdge))
        assertEquals("compatible", LoopbackHttp.resolveAndroidVideoOutput("compatible", normal))
        assertEquals("compatible", LoopbackHttp.resolveAndroidVideoOutput("auto", greenEdge))
        assertEquals("standard", LoopbackHttp.resolveAndroidVideoOutput("auto", normal))
        assertEquals("standard", LoopbackHttp.resolveAndroidVideoOutput(null, normal))
        assertEquals("compatible", LoopbackHttp.resolveAndroidVideoOutput("bogus", greenEdge))
        assertEquals(
            "compatible",
            LoopbackHttp.resolveAndroidVideoOutput("AUTO", listOf("unknown", "h726")),
        )
    }
}
