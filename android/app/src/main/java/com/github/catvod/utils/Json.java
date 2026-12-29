package com.github.catvod.utils;

import com.google.gson.Gson;
import com.google.gson.JsonElement;
import com.google.gson.JsonParser;

/** TVBox 宿主 ABI（Json 工具子集）。 */
public class Json {

    private static final Gson GSON = new Gson();

    public static String toJson(Object object) {
        return GSON.toJson(object);
    }

    public static JsonElement parse(String json) {
        return JsonParser.parseString(json);
    }

    public static <T> T parse(String json, Class<T> type) {
        return GSON.fromJson(json, type);
    }

    public static boolean isEmpty(String json) {
        return json == null || json.trim().isEmpty()
                || "{}".equals(json.trim()) || "[]".equals(json.trim());
    }
}
