/**
 * This file is a part of media_kit (https://github.com/media-kit/media-kit).
 * <p>
 * Copyright © 2021 & onwards, Hitesh Kumar Saini <saini123hitesh@gmail.com>.
 * All rights reserved.
 * Use of this source code is governed by MIT license that can be found in the LICENSE file.
 */
package com.alexmercerind.media_kit_video;

import android.graphics.SurfaceTexture;
import android.os.Handler;
import android.os.Looper;
import android.util.Log;
import android.view.Surface;

import java.lang.reflect.Method;
import java.util.HashSet;
import java.util.Locale;
import java.util.Objects;

import io.flutter.view.TextureRegistry;

public class VideoOutput implements TextureRegistry.SurfaceProducer.Callback {
    private static final String TAG = "VideoOutput";
    private static final Method newGlobalObjectRef;
    private static final Method deleteGlobalObjectRef;
    private static final HashSet<Long> deletedGlobalObjectRefs = new HashSet<>();
    private static final Handler handler = new Handler(Looper.getMainLooper());

    static {
        try {
            // com.alexmercerind.mediakitandroidhelper.MediaKitAndroidHelper is part of package:media_kit_libs_android_video & package:media_kit_libs_android_audio packages.
            // Use reflection to invoke methods of com.alexmercerind.mediakitandroidhelper.MediaKitAndroidHelper.
            Class<?> mediaKitAndroidHelperClass = Class.forName("com.alexmercerind.mediakitandroidhelper.MediaKitAndroidHelper");
            newGlobalObjectRef = mediaKitAndroidHelperClass.getDeclaredMethod("newGlobalObjectRef", Object.class);
            deleteGlobalObjectRef = mediaKitAndroidHelperClass.getDeclaredMethod("deleteGlobalObjectRef", long.class);
            newGlobalObjectRef.setAccessible(true);
            deleteGlobalObjectRef.setAccessible(true);
        } catch (Throwable e) {
            Log.i("media_kit", "package:media_kit_libs_android_video missing. Make sure you have added it to pubspec.yaml.");
            throw new RuntimeException("Failed to initialize com.alexmercerind.media_kit_video.VideoOutput.");
        }
    }

    private long id = 0;
    private long wid = 0;

    private final TextureUpdateCallback textureUpdateCallback;

    // Standard output: Flutter SurfaceProducer (ImageReader/HardwareBuffer
    // backed). Exactly one of surfaceProducer / surfaceTextureEntry is
    // non-null, selected by useSurfaceTexture at creation time.
    private final boolean useSurfaceTexture;
    private final TextureRegistry.SurfaceProducer surfaceProducer;

    // Compatible output: classic SurfaceTexture. Some hardware decoders
    // (e.g. H726 / 海精灵 S1) leak stride padding as a green edge through
    // the SurfaceProducer path; sampling a SurfaceTexture applies its
    // transform matrix (including decoder crop) and hides the padding.
    private final TextureRegistry.SurfaceTextureEntry surfaceTextureEntry;
    private final SurfaceTexture surfaceTexture;
    private final Surface surfaceTextureSurface;
    private int surfaceTextureWidth = 0;
    private int surfaceTextureHeight = 0;
    private boolean disposed = false;

    private final Object lock = new Object();

    VideoOutput(TextureRegistry textureRegistryReference, TextureUpdateCallback textureUpdateCallback) {
        this(textureRegistryReference, textureUpdateCallback, false);
    }

    VideoOutput(TextureRegistry textureRegistryReference, TextureUpdateCallback textureUpdateCallback, boolean useSurfaceTexture) {
        this.textureUpdateCallback = textureUpdateCallback;
        this.useSurfaceTexture = useSurfaceTexture;

        if (useSurfaceTexture) {
            surfaceProducer = null;
            surfaceTextureEntry = textureRegistryReference.createSurfaceTexture();
            surfaceTexture = surfaceTextureEntry.surfaceTexture();
            surfaceTextureSurface = new Surface(surfaceTexture);
            id = surfaceTextureEntry.id();
            // NOTE: do not set our own OnFrameAvailableListener on the
            // SurfaceTexture; that would replace the Flutter engine's
            // frame-available callback and freeze the texture.
            // wid is created lazily on first setSurfaceSize so mpv never
            // attaches to a 0x0 surface.
        } else {
            surfaceTextureEntry = null;
            surfaceTexture = null;
            surfaceTextureSurface = null;
            surfaceProducer = textureRegistryReference.createSurfaceProducer();
            surfaceProducer.setCallback(this);
        }
    }

    public void dispose() {
        synchronized (lock) {
            if (disposed) {
                return;
            }
            disposed = true;
            if (useSurfaceTexture) {
                // Notify Dart with wid = 0 first (mpv vo -> null), then
                // release after the same grace period as the producer path.
                textureUpdateCallback.onTextureUpdate(id, 0, surfaceTextureWidth, surfaceTextureHeight);
                if (wid != 0) {
                    final long widReference = wid;
                    handler.postDelayed(() -> deleteGlobalObjectRef(widReference), 5000);
                    wid = 0;
                }
                try {
                    surfaceTextureSurface.release();
                } catch (Throwable e) {
                    Log.e(TAG, "dispose", e);
                }
                try {
                    surfaceTextureEntry.release();
                } catch (Throwable e) {
                    Log.e(TAG, "dispose", e);
                }
                return;
            }
            try {
                surfaceProducer.getSurface().release();
            } catch (Throwable e) {
                Log.e(TAG, "dispose", e);
            }
            try {
                surfaceProducer.release();
            } catch (Throwable e) {
                Log.e(TAG, "dispose", e);
            }
            onSurfaceCleanup();
        }
    }

    public void setSurfaceSize(int width, int height) {
        setSurfaceSize(width, height, false);
    }

    private void setSurfaceSize(int width, int height, boolean force) {
        synchronized (lock) {
            if (disposed) {
                return;
            }
            try {
                if (useSurfaceTexture) {
                    if (width <= 0 || height <= 0) {
                        return;
                    }
                    if (!force && surfaceTextureWidth == width && surfaceTextureHeight == height && wid != 0) {
                        return;
                    }
                    surfaceTextureWidth = width;
                    surfaceTextureHeight = height;
                    // Keep the buffer size aligned with the video size so
                    // decoder stride padding stays outside the sampled area.
                    surfaceTexture.setDefaultBufferSize(width, height);
                    if (wid == 0) {
                        wid = newGlobalObjectRef(surfaceTextureSurface);
                    }
                    textureUpdateCallback.onTextureUpdate(id, wid, width, height);
                    return;
                }
                if (!force && surfaceProducer.getWidth() == width && surfaceProducer.getHeight() == height) {
                    return;
                }
                surfaceProducer.setSize(width, height);
                onSurfaceAvailable();
            } catch (Throwable e) {
                Log.e(TAG, "setSurfaceSize", e);
            }
        }
    }

    @Override
    public void onSurfaceAvailable() {
        synchronized (lock) {
            if (useSurfaceTexture || disposed) {
                return;
            }
            Log.i(TAG, "onSurfaceAvailable");
            id = surfaceProducer.id();
            wid = newGlobalObjectRef(surfaceProducer.getSurface());
            textureUpdateCallback.onTextureUpdate(id, wid, surfaceProducer.getWidth(), surfaceProducer.getHeight());
        }
    }

    @Override
    public void onSurfaceCleanup() {
        synchronized (lock) {
            if (useSurfaceTexture) {
                return;
            }
            Log.i(TAG, "onSurfaceCleanup");
            textureUpdateCallback.onTextureUpdate(id, 0, surfaceProducer.getWidth(), surfaceProducer.getHeight());
            if (wid != 0) {
                final long widReference = wid;
                handler.postDelayed(() -> deleteGlobalObjectRef(widReference), 5000);
            }
        }
    }

    private static long newGlobalObjectRef(Object object) {
        Log.i(TAG, String.format(Locale.ENGLISH, "newGlobalRef: object = %s", object));
        try {
            return (long) Objects.requireNonNull(newGlobalObjectRef.invoke(null, object));
        } catch (Throwable e) {
            Log.e(TAG, "newGlobalRef", e);
            return 0;
        }
    }

    private static void deleteGlobalObjectRef(long ref) {
        if (deletedGlobalObjectRefs.contains(ref)) {
            Log.i(TAG, String.format(Locale.ENGLISH, "deleteGlobalObjectRef: ref = %d ALREADY DELETED", ref));
            return;
        }
        if (deletedGlobalObjectRefs.size() > 100) {
            deletedGlobalObjectRefs.clear();
        }
        deletedGlobalObjectRefs.add(ref);
        Log.i(TAG, String.format(Locale.ENGLISH, "deleteGlobalObjectRef: ref = %d", ref));
        try {
            deleteGlobalObjectRef.invoke(null, ref);
        } catch (Throwable e) {
            Log.e(TAG, "deleteGlobalObjectRef", e);
        }
    }
}
