package com.github.catvod.utils;

import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.TimeUnit;

import okhttp3.Cookie;
import okhttp3.CookieJar;
import okhttp3.FormBody;
import okhttp3.HttpUrl;
import okhttp3.Headers;
import okhttp3.MediaType;
import okhttp3.OkHttpClient;
import okhttp3.Request;
import okhttp3.RequestBody;
import okhttp3.Response;

/** TVBox 宿主 ABI（经典 utils.OkHttp 签名子集）。 */
public class OkHttp {

    // 内存 CookieJar：Bili 等爬虫靠 buvid 等 cookie 过风控，
    // 裸客户端无 cookie 时 API 返回无 data 的错误 JSON。
    private static final Map<String, List<Cookie>> COOKIES =
            new ConcurrentHashMap<>();

    private static final CookieJar COOKIE_JAR = new CookieJar() {
        @Override
        public void saveFromResponse(HttpUrl url, List<Cookie> cookies) {
            COOKIES.put(url.host(), new ArrayList<>(cookies));
        }

        @Override
        public List<Cookie> loadForRequest(HttpUrl url) {
            List<Cookie> cookies = COOKIES.get(url.host());
            return cookies != null ? cookies : new ArrayList<>();
        }
    };

    // 默认浏览器 UA：裸 okhttp UA 易被站点风控拦截；爬虫
    // 自带 User-Agent 时不覆盖（拦截器只补缺失）。
    private static final String DEFAULT_UA =
            "Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 "
                    + "(KHTML, like Gecko) Chrome/120.0 Mobile Safari/537.36";

    private static final OkHttpClient CLIENT = new OkHttpClient.Builder()
            .cookieJar(COOKIE_JAR)
            .addInterceptor(chain -> {
                okhttp3.Request request = chain.request();
                if (request.header("User-Agent") == null) {
                    request = request.newBuilder()
                            .header("User-Agent", DEFAULT_UA).build();
                }
                return chain.proceed(request);
            })
            .connectTimeout(15, TimeUnit.SECONDS)
            .readTimeout(30, TimeUnit.SECONDS)
            .writeTimeout(30, TimeUnit.SECONDS)
            .build();

    public static OkHttpClient client() {
        return CLIENT;
    }

    public static String string(String url) {
        return string(url, null);
    }

    public static String string(String url, Map<String, String> headers) {
        try {
            Request.Builder builder = new Request.Builder().url(url);
            if (headers != null) builder.headers(Headers.of(headers));
            try (Response response = CLIENT.newCall(builder.build()).execute()) {
                return response.body() != null ? response.body().string() : "";
            }
        } catch (Exception e) {
            return "";
        }
    }

    public static String post(String url, Map<String, String> params) {
        return post(url, params, null);
    }

    public static String post(String url, Map<String, String> params,
                              Map<String, String> headers) {
        try {
            FormBody.Builder form = new FormBody.Builder();
            if (params != null) {
                for (Map.Entry<String, String> entry : params.entrySet()) {
                    form.add(entry.getKey(), entry.getValue());
                }
            }
            Request.Builder builder = new Request.Builder().url(url).post(form.build());
            if (headers != null) builder.headers(Headers.of(headers));
            try (Response response = CLIENT.newCall(builder.build()).execute()) {
                return response.body() != null ? response.body().string() : "";
            }
        } catch (Exception e) {
            return "";
        }
    }

    public static String post(String url, String json) {
        try {
            RequestBody body = RequestBody.create(json,
                    MediaType.parse("application/json; charset=utf-8"));
            Request request = new Request.Builder().url(url).post(body).build();
            try (Response response = CLIENT.newCall(request).execute()) {
                return response.body() != null ? response.body().string() : "";
            }
        } catch (Exception e) {
            return "";
        }
    }
}
