package com.github.catvod.utils;

import java.util.Map;
import java.util.concurrent.TimeUnit;

import okhttp3.FormBody;
import okhttp3.Headers;
import okhttp3.MediaType;
import okhttp3.OkHttpClient;
import okhttp3.Request;
import okhttp3.RequestBody;
import okhttp3.Response;

/** TVBox 宿主 ABI（经典 utils.OkHttp 签名子集）。 */
public class OkHttp {

    private static final OkHttpClient CLIENT = new OkHttpClient.Builder()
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
