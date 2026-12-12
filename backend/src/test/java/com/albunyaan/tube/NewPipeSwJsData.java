package com.albunyaan.tube;

/**
 * NewPipe 0.27.1 reads the WEB client version from {@code sw.js_data} (#1520) once per JVM, before its first InnerTube
 * call; its value sits at {@code [0][2][0][0][16]}. Fake downloaders answer it with this minimal body.
 */
public final class NewPipeSwJsData {
    public static final String URL = "https://www.youtube.com/sw.js_data";
    public static final String BODY = ")]}'\n[[null,null,[[[" + "null,".repeat(16) + "\"2.20260120.01.00\"]]]]]";

    private NewPipeSwJsData() {}
}
