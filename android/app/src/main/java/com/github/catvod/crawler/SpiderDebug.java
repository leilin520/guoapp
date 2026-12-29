package com.github.catvod.crawler;

import android.util.Log;

/** TVBox 宿主 ABI：爬虫日志入口。 */
public class SpiderDebug {

    public static void log(String msg) {
        Log.d("SpiderDebug", msg == null ? "" : msg);
    }

    public static void log(Throwable e) {
        Log.d("SpiderDebug", "", e);
    }
}
