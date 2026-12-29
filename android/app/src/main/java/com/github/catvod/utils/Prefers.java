package com.github.catvod.utils;

import android.content.Context;
import android.content.SharedPreferences;

/** TVBox 宿主 ABI（Prefers 键值存储子集）。 */
public class Prefers {

    private static SharedPreferences prefs;

    public static void init(Context context) {
        prefs = context.getApplicationContext()
                .getSharedPreferences("catvod_spider", Context.MODE_PRIVATE);
    }

    public static String getString(String key) {
        return getString(key, "");
    }

    public static String getString(String key, String def) {
        return prefs != null ? prefs.getString(key, def) : def;
    }

    public static void put(String key, String value) {
        if (prefs != null) prefs.edit().putString(key, value).apply();
    }

    public static int getInt(String key) {
        return getInt(key, 0);
    }

    public static int getInt(String key, int def) {
        return prefs != null ? prefs.getInt(key, def) : def;
    }

    public static void put(String key, int value) {
        if (prefs != null) prefs.edit().putInt(key, value).apply();
    }

    public static boolean getBoolean(String key) {
        return getBoolean(key, false);
    }

    public static boolean getBoolean(String key, boolean def) {
        return prefs != null ? prefs.getBoolean(key, def) : def;
    }

    public static void put(String key, boolean value) {
        if (prefs != null) prefs.edit().putBoolean(key, value).apply();
    }
}
