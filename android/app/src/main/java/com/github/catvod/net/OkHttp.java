package com.github.catvod.net;

import java.util.Map;

import okhttp3.OkHttpClient;

/** TVBox 宿主 ABI（net.OkHttp 转发 utils 实现）。 */
public class OkHttp {

    public static OkHttpClient client() {
        return com.github.catvod.utils.OkHttp.client();
    }

    public static String string(String url) {
        return com.github.catvod.utils.OkHttp.string(url);
    }

    public static String string(String url, Map<String, String> headers) {
        return com.github.catvod.utils.OkHttp.string(url, headers);
    }
}
